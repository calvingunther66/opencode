import Foundation
import Network

public struct HTTPRequest: Sendable {
  public let method: String
  public let path: String
  /// Names are lowercase.
  public let headers: [String: String]
  public let body: Data
}

/// Writes one response. The connection closes after it, which also marks the end of a streamed body.
public struct HTTPResponse: Sendable {
  let connection: NWConnection

  public func send(status: Int, json body: Data) async throws {
    try await connection.write(head(status, "application/json", length: body.count) + body)
  }

  public func startEvents() async throws {
    try await connection.write(head(200, "text/event-stream", length: nil))
  }

  public func event(_ data: Data) async throws {
    try await connection.write(Data("data: ".utf8) + data + Data("\n\n".utf8))
  }

  private func head(_ status: Int, _ type: String, length: Int?) -> Data {
    let reasons = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 503: "Service Unavailable"]
    var lines = [
      "HTTP/1.1 \(status) \(reasons[status] ?? "Error")", "Content-Type: \(type)", "Cache-Control: no-store",
      "Connection: close",
    ]
    if let length { lines.append("Content-Length: \(length)") }
    return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
  }
}

/// A small HTTP/1.1 server on the loopback interface. usbmuxd delivers USB connections there, and nothing on the phone's
/// Wi-Fi or cellular networks can reach it.
public actor HTTPServer {
  public typealias Handler = @Sendable (HTTPRequest, HTTPResponse) async -> Void

  private static let maxHead = 64 * 1024
  private static let maxBody = 32 * 1024 * 1024

  private let port: UInt16
  private let handler: Handler
  private let queue = DispatchQueue(label: "ai.opencode.phone.http")
  private var listener: NWListener?
  private var connections: [UUID: Task<Void, Never>] = [:]

  /// Port 0 picks a free one, which `start` returns.
  public init(port: UInt16, handler: @escaping Handler) {
    self.port = port
    self.handler = handler
  }

  @discardableResult
  public func start() async throws -> UInt16 {
    if let listener, let port = listener.port { return port.rawValue }
    let parameters = NWParameters.tcp
    parameters.allowLocalEndpointReuse = true
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
    let listener = try NWListener(using: parameters)
    self.listener = listener
    listener.newConnectionHandler = { [weak self] connection in
      Task { await self?.accept(connection) }
    }
    do {
      return try await withCheckedThrowingContinuation { continuation in
        let once = Once(continuation)
        listener.stateUpdateHandler = { state in
          switch state {
          case .ready: once.resume(.success(listener.port?.rawValue ?? 0))
          case .failed(let error): once.resume(.failure(error))
          case .cancelled: once.resume(.failure(CancellationError()))
          default: break
          }
        }
        listener.start(queue: queue)
      }
    } catch {
      self.listener = nil
      throw error
    }
  }

  /// Stops listening and cancels every request in progress.
  public func stop() {
    listener?.cancel()
    listener = nil
    for task in connections.values { task.cancel() }
  }

  private func accept(_ connection: NWConnection) {
    let id = UUID()
    connection.start(queue: queue)
    connections[id] = Task {
      await serve(connection)
      connection.cancel()
      connections[id] = nil
    }
  }

  private nonisolated func serve(_ connection: NWConnection) async {
    let response = HTTPResponse(connection: connection)
    guard let request = try? await read(connection) else { return }
    // Browsers send Origin with every cross-site POST. No page, on the phone or the Mac, has business here.
    if request.headers["origin"] != nil {
      try? await response.send(status: 403, json: Data(#"{"error":{"message":"Browser requests aren't allowed."}}"#.utf8))
      return
    }
    // The client closing its side means it gave up, so stop generating rather than heat the phone for nobody.
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await self.handler(request, response) }
      group.addTask { await connection.closed() }
      await group.next()
      group.cancelAll()
      connection.cancel()
    }
  }

  private nonisolated func read(_ connection: NWConnection) async throws -> HTTPRequest? {
    var buffer = Data()
    let separator = Data("\r\n\r\n".utf8)
    var end = buffer.range(of: separator)
    while end == nil {
      guard buffer.count < Self.maxHead, let chunk = try await connection.read() else { return nil }
      buffer += chunk
      end = buffer.range(of: separator)
    }
    guard let end else { return nil }
    let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
    let start = lines[0].split(separator: " ")
    guard start.count == 3 else { return nil }
    let headers = Dictionary(
      lines.dropFirst().compactMap { line -> (String, String)? in
        guard let colon = line.firstIndex(of: ":") else { return nil }
        return (line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
      }, uniquingKeysWith: { first, _ in first })
    let length = headers["content-length"].flatMap(Int.init) ?? 0
    guard (0...Self.maxBody).contains(length) else { return nil }
    var body = Data(buffer[end.upperBound...])
    while body.count < length {
      guard let chunk = try await connection.read() else { return nil }
      body += chunk
    }
    let path = start[1].split(separator: "?", omittingEmptySubsequences: false).first.map(String.init) ?? "/"
    return HTTPRequest(method: String(start[0]), path: path, headers: headers, body: body.prefix(length))
  }
}

/// `NWListener` reports its state many times; a continuation may only resume once.
private final class Once<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Value, Error>?

  init(_ continuation: CheckedContinuation<Value, Error>) {
    self.continuation = continuation
  }

  func resume(_ result: Result<Value, Error>) {
    lock.lock()
    let continuation = self.continuation
    self.continuation = nil
    lock.unlock()
    continuation?.resume(with: result)
  }
}

extension NWConnection {
  /// Nil once the other side has closed.
  fileprivate func read() async throws -> Data? {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, _, error in
          if let error { return continuation.resume(throwing: error) }
          continuation.resume(returning: data.flatMap { $0.isEmpty ? nil : $0 })
        }
      }
    } onCancel: {
      cancel()
    }
  }

  fileprivate func closed() async {
    while (try? await read()) != nil {}
  }

  fileprivate func write(_ data: Data) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      send(content: data, completion: .contentProcessed { error in
        if let error { return continuation.resume(throwing: error) }
        continuation.resume()
      })
    }
  }
}

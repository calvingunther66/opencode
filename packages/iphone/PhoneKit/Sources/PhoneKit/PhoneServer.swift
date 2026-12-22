import Foundation

/// `GET /status`. Keep in sync with `IPhone.Status` in packages/util/src/iphone.ts.
public struct PhoneStatus: Sendable, Encodable, Equatable {
  public enum State: String, Sendable, Encodable {
    case empty, downloading, loading, ready, failed
  }

  public struct Model: Sendable, Encodable, Equatable {
    public let id: String
    public let name: String
    public let family: String
    public let context: Int
    public let output: Int

    public init(id: String, name: String, family: String, context: Int, output: Int) {
      self.id = id
      self.name = name
      self.family = family
      self.context = context
      self.output = output
    }
  }

  public struct Speed: Sendable, Encodable, Equatable {
    public let prefill: Double
    public let decode: Double

    public init(prefill: Double, decode: Double) {
      self.prefill = prefill
      self.decode = decode
    }
  }

  public var state: State
  public var detail: String?
  public var model: Model?
  public var speed: Speed?
  public var thermal: String
  /// Bytes the app can still allocate before iOS ends it.
  public var memory: Int?

  public init(
    state: State, detail: String? = nil, model: Model? = nil, speed: Speed? = nil, thermal: String, memory: Int? = nil
  ) {
    self.state = state
    self.detail = detail
    self.model = model
    self.speed = speed
    self.thermal = thermal
    self.memory = memory
  }
}

/// The API OpenCode talks to over the cable: the OpenAI chat protocol, plus the phone's status.
public struct PhoneServer: Sendable {
  /// Keep in sync with `IPhone.port` in packages/util/src/iphone.ts.
  public static let port: UInt16 = 41434

  private let generator: Generator
  private let status: @Sendable () async -> PhoneStatus
  private let finished: @Sendable (Usage) async -> Void
  private let patience: Duration

  /// A streamed reply starts after `patience` even if the model is still reading. A long prompt takes minutes to read,
  /// and OpenCode gives up on a request whose response hasn't started within five.
  public init(
    generator: Generator, patience: Duration = .seconds(15), status: @escaping @Sendable () async -> PhoneStatus,
    finished: @escaping @Sendable (Usage) async -> Void = { _ in }
  ) {
    self.generator = generator
    self.patience = patience
    self.status = status
    self.finished = finished
  }

  public func handle(_ request: HTTPRequest, _ response: HTTPResponse) async {
    switch (request.method, request.path) {
    case ("GET", "/status"):
      try? await response.send(status: 200, json: encode(await status()))
    case ("GET", "/v1/models"):
      let status = await status()
      let models = status.state == .ready ? [status.model].compactMap { $0 } : []
      let data = models.map { JSON.object(["id": .string($0.id), "object": .string("model")]) }
      try? await response.send(status: 200, json: encode(JSON.object(["object": .string("list"), "data": .array(data)])))
    case ("POST", "/v1/chat/completions"):
      await complete(request, response)
    default:
      try? await response.send(status: 404, json: encode(failure(.invalid("Not found."))))
    }
  }

  private func complete(_ request: HTTPRequest, _ response: HTTPResponse) async {
    let stream = EventStream(response)
    var timer: Task<Void, Error>?
    do {
      let chat: ChatRequest
      do {
        chat = try JSONDecoder().decode(ChatRequest.self, from: request.body)
      } catch {
        throw PhoneError.invalid("The request isn't a valid chat completion.")
      }
      let prompt = try chat.prompt()
      let reply = Reply(model: chat.model ?? "")
      if chat.stream != true {
        var events: [GenerationEvent] = []
        try await generator.generate(prompt) { events.append($0) }
        if case .done(let usage, _)? = events.last { await finished(usage) }
        return try await response.send(status: 200, json: encode(reply.whole(events)))
      }
      timer = Task {
        try await Task.sleep(for: patience)
        try await stream.start()
      }
      defer { timer?.cancel() }
      var calls = 0
      try await generator.generate(prompt) { event in
        if case .done(let usage, _) = event {
          await finished(usage)
          try await stream.send(encode(reply.finish(event, calls: calls)))
          if chat.stream_options?.include_usage == true { try await stream.send(encode(reply.usage(usage))) }
          return try await stream.send(Data("[DONE]".utf8))
        }
        try await stream.send(encode(reply.chunk(event, call: calls)))
        if case .call = event { calls += 1 }
      }
    } catch is CancellationError {
      return
    } catch {
      let error = error as? PhoneError ?? .engine(error.localizedDescription)
      let body = encode(failure(error))
      // Until the stream starts, a failure can still be reported with a proper status.
      timer?.cancel()
      _ = await timer?.result
      if await stream.started {
        try? await stream.send(body)
      } else {
        try? await response.send(status: error.status, json: body)
      }
    }
  }

  private func failure(_ error: PhoneError) -> JSON {
    .object(["error": .object(["message": .string(error.message), "code": .string(error.code)])])
  }
}

/// Starts an event stream once, whether the first token or the timer gets there first.
private actor EventStream {
  private let response: HTTPResponse
  private var head: Task<Void, Error>?

  init(_ response: HTTPResponse) {
    self.response = response
  }

  var started: Bool { head != nil }

  func start() async throws {
    let head = self.head ?? Task { try await response.startEvents() }
    self.head = head
    try await head.value
  }

  func send(_ data: Data) async throws {
    try await start()
    try await response.event(data)
  }
}

extension PhoneError {
  public var message: String {
    switch self {
    case .invalid(let message), .notReady(let message), .contextOverflow(let message), .engine(let message):
      return message
    }
  }

  fileprivate var code: String {
    switch self {
    case .invalid: return "invalid_request"
    case .notReady: return "model_not_ready"
    case .contextOverflow: return "context_length_exceeded"
    case .engine: return "engine_error"
    }
  }

  fileprivate var status: Int {
    switch self {
    case .invalid, .contextOverflow: return 400
    case .notReady: return 503
    case .engine: return 500
    }
  }
}

private func encode(_ value: some Encodable) -> Data {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
  return (try? encoder.encode(value)) ?? Data("{}".utf8)
}

/// Writes generation events in the shapes of the OpenAI chat protocol.
private struct Reply {
  let id = "chatcmpl-" + UUID().uuidString
  let created = Date().timeIntervalSince1970.rounded()
  let model: String

  func chunk(_ event: GenerationEvent, call index: Int) -> JSON {
    switch event {
    case .reasoning(let text): return delta(["reasoning_content": .string(text)])
    case .text(let text): return delta(["content": .string(text)])
    case .call(let call):
      guard case .object(var fields) = encoded(call) else { return delta([:]) }
      fields["index"] = .number(Double(index))
      return delta(["tool_calls": .array([.object(fields)])])
    case .done: return delta([:])
    }
  }

  func finish(_ event: GenerationEvent, calls: Int) -> JSON {
    delta([:], finish: reason(event, calls: calls))
  }

  func usage(_ usage: Usage) -> JSON {
    envelope("chat.completion.chunk", ["choices": .array([]), "usage": encoded(usage)])
  }

  func whole(_ events: [GenerationEvent]) -> JSON {
    var text = ""
    var reasoning = ""
    var calls: [JSON] = []
    for event in events {
      switch event {
      case .text(let chunk): text += chunk
      case .reasoning(let chunk): reasoning += chunk
      case .call(let call): calls.append(encoded(call))
      case .done: break
      }
    }
    var message: [String: JSON] = ["role": .string("assistant"), "content": .string(text)]
    if !reasoning.isEmpty { message["reasoning_content"] = .string(reasoning) }
    if !calls.isEmpty { message["tool_calls"] = .array(calls) }
    var fields: [String: JSON] = [:]
    var finish = "stop"
    if let last = events.last, case .done(let usage, _) = last {
      fields["usage"] = encoded(usage)
      finish = reason(last, calls: calls.count)
    }
    fields["choices"] = .array([
      .object(["index": .number(0), "message": .object(message), "finish_reason": .string(finish)])
    ])
    return envelope("chat.completion", fields)
  }

  private func reason(_ event: GenerationEvent, calls: Int) -> String {
    if calls > 0 { return "tool_calls" }
    if case .done(_, truncated: true) = event { return "length" }
    return "stop"
  }

  private func delta(_ delta: [String: JSON], finish: String? = nil) -> JSON {
    envelope(
      "chat.completion.chunk",
      [
        "choices": .array([
          .object([
            "index": .number(0), "delta": .object(delta), "finish_reason": finish.map { .string($0) } ?? .null,
          ])
        ])
      ])
  }

  private func encoded(_ call: FunctionCall) -> JSON {
    .object([
      "id": .string(call.id), "type": .string("function"),
      "function": .object(["name": .string(call.name), "arguments": .string(call.arguments.text)]),
    ])
  }

  private func encoded(_ usage: Usage) -> JSON {
    .object([
      "prompt_tokens": .number(Double(usage.prompt)),
      "completion_tokens": .number(Double(usage.completion)),
      "total_tokens": .number(Double(usage.prompt + usage.completion)),
      "prompt_tokens_details": .object(["cached_tokens": .number(Double(usage.cached))]),
    ])
  }

  private func envelope(_ object: String, _ fields: [String: JSON]) -> JSON {
    .object(
      fields.merging([
        "id": .string(id), "object": .string(object), "created": .number(created), "model": .string(model),
      ]) { value, _ in value })
  }
}

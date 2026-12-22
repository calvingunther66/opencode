import CryptoKit
import Foundation

enum DownloadError: LocalizedError {
  case noSpace(String)
  case server(Int)
  case corrupted

  var errorDescription: String? {
    switch self {
    case .noSpace(let size): return "Free up \(size) on this iPhone, then try again."
    case .server(let status): return "The download server answered \(status)."
    case .corrupted: return "The downloaded file was damaged. Download it again."
    }
  }
}

/// Downloads a model in a background session, so it carries on while the phone is locked or the app is closed.
final class ModelDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  enum Event {
    case progress(String, Double)
    case finished(String, Result<URL, Error>)
  }

  let events: AsyncStream<Event>
  private let continuation: AsyncStream<Event>.Continuation
  private lazy var session = URLSession(
    configuration: .background(withIdentifier: "ai.opencode.phone.models"), delegate: self, delegateQueue: nil)

  override init() {
    (events, continuation) = AsyncStream.makeStream()
    super.init()
  }

  /// The model a download from an earlier launch is still fetching.
  func running() async -> String? {
    await session.allTasks.first?.taskDescription
  }

  func start(_ model: PhoneModel) throws {
    let values = try URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    if let free = values.volumeAvailableCapacityForImportantUsage, free < model.bytesInUse {
      throw DownloadError.noSpace(ByteCountFormatter.string(fromByteCount: model.bytesInUse, countStyle: .file))
    }
    let task = session.downloadTask(with: model.url)
    task.taskDescription = model.id
    task.countOfBytesClientExpectsToReceive = model.bytes
    task.resume()
  }

  func cancel() async {
    for task in await session.allTasks { task.cancel() }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    guard let model = PhoneModel.all.first(where: { $0.id == downloadTask.taskDescription }) else { return }
    continuation.yield(.progress(model.id, Double(totalBytesWritten) / Double(model.bytes)))
  }

  /// The file at `location` is gone once this returns, so it is checked and moved right here on the session's queue.
  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
  ) {
    guard let model = PhoneModel.all.first(where: { $0.id == downloadTask.taskDescription }) else { return }
    continuation.yield(
      .finished(
        model.id,
        Result {
          let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
          guard status == 200 else { throw DownloadError.server(status) }
          guard try sha256(location) == model.sha256 else { throw DownloadError.corrupted }
          var directory = PhoneModel.directory
          try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
          var values = URLResourceValues()
          values.isExcludedFromBackup = true
          try directory.setResourceValues(values)
          try? FileManager.default.removeItem(at: model.file)
          try FileManager.default.moveItem(at: location, to: model.file)
          return model.file
        }))
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let error, let id = task.taskDescription else { return }
    continuation.yield(.finished(id, .failure(error)))
  }

  private func sha256(_ file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while try autoreleasepool(invoking: {
      guard let chunk = try handle.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty else { return false }
      hash.update(data: chunk)
      return true
    }) {}
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
}

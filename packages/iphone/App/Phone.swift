import Foundation
import Observation
import PhoneKit
import UIKit
import os

/// The app's state: which model is loaded, and the server OpenCode reaches over the cable.
@MainActor @Observable
final class Phone {
  enum State: Equatable {
    case empty
    case downloading(Double)
    case loading
    case ready
    case failed(String)
  }

  private(set) var state = State.empty
  private(set) var serving = false
  private(set) var speed: PhoneStatus.Speed?
  private(set) var replies = 0
  /// Explains a setting the app changed by itself.
  private(set) var notice: String?

  var model: PhoneModel {
    didSet {
      guard model != oldValue else { return }
      if let context, !model.contexts.contains(context) { return self.context = nil }
      settingsChanged()
    }
  }
  /// The context size to load. Nil loads the largest that leaves `memoryReserve` free.
  var context: Int? {
    didSet { if context != oldValue { settingsChanged() } }
  }
  /// The context size that is loaded, or being tried.
  private(set) var window: Int
  var thinking: Bool {
    didSet { if thinking != oldValue { settingsChanged() } }
  }

  /// iOS closes an app that reaches its memory limit, so an automatic context stays this far below it.
  private static let memoryReserve = 500_000_000

  private let defaults = UserDefaults.standard
  private let generator = Generator()
  private let download = ModelDownload()
  private var server: HTTPServer?
  private var load: Task<Void, Never>?
  private var launched = false

  init() {
    let model = PhoneModel.all.first { $0.id == UserDefaults.standard.string(forKey: "model") } ?? PhoneModel.all[0]
    let saved = UserDefaults.standard.integer(forKey: "contextSize")
    self.model = model
    context = model.contexts.contains(saved) ? saved : nil
    window = model.contexts.last!
    thinking = UserDefaults.standard.bool(forKey: "thinking")
  }

  func launch() async {
    guard !launched else { return }
    launched = true
    let phone = PhoneServer(
      generator: generator,
      status: { [weak self] in await self?.status() ?? PhoneStatus(state: .failed, thermal: "unknown") },
      finished: { [weak self] in await self?.record($0) })
    server = HTTPServer(port: PhoneServer.port) { await phone.handle($0, $1) }
    await resume()
    let canLoad = recoverFromCrash()
    if let id = await download.running() {
      if let running = PhoneModel.all.first(where: { $0.id == id }) { model = running }
      state = .downloading(0)
    } else if canLoad {
      reload()
    } else {
      state = .failed("The app closed while loading \(model.name), probably out of memory. Close other apps, then try again.")
    }
    for await event in download.events { received(event) }
  }

  func resume() async {
    guard let server else { return }
    // A locked phone would cut the connection in the middle of a task.
    UIApplication.shared.isIdleTimerDisabled = true
    do {
      try await server.start()
      serving = true
    } catch {
      serving = false
      notice = "Couldn't open the USB connection: \(error.localizedDescription)"
    }
  }

  func pause() async {
    UIApplication.shared.isIdleTimerDisabled = false
    serving = false
    await server?.stop()
  }

  func startDownload() {
    do {
      try download.start(model)
      state = .downloading(0)
    } catch {
      state = .failed(error.localizedDescription)
    }
  }

  func cancelDownload() async {
    await download.cancel()
    state = .empty
  }

  func deleteModel() async {
    load?.cancel()
    await generator.use(nil)
    model.delete()
    defaults.removeObject(forKey: limitKey)
    speed = nil
    state = .empty
  }

  func reload() {
    let previous = load
    let (model, thinking) = (model, thinking)
    let limit = defaults.object(forKey: limitKey) as? Int ?? .max
    let automatic = model.contexts.filter { $0 <= limit }.reversed()
    let sizes = context.map { [$0] } ?? Array(automatic)
    window = sizes[0]
    guard model.isDownloaded else {
      state = .empty
      load = Task {
        await previous?.value
        await generator.use(nil)
      }
      return
    }
    state = .loading
    load = Task {
      await previous?.value
      // Two models don't fit in memory, so the old one goes first.
      await generator.use(nil)
      defer { defaults.removeObject(forKey: "loading") }
      for size in sizes {
        guard !Task.isCancelled else { return }
        window = size
        defaults.set(size, forKey: "loading")
        do {
          let engine = try await Task.detached {
            let engine = try await LiteRTEngine(model: model, context: size, thinking: thinking)
            // The runtime claims most of its memory for the first reply, whatever its length.
            try await engine.warmUp()
            return engine
          }.value
          guard !Task.isCancelled else { return }
          if size != sizes.last && os_proc_available_memory() < Self.memoryReserve { continue }
          if size > limit { defaults.removeObject(forKey: limitKey) }
          await generator.use(engine)
          state = .ready
          return
        } catch {
          if size == sizes.last && !Task.isCancelled { state = .failed(String(describing: error)) }
        }
      }
    }
  }

  /// Where the largest context to try is kept, once a larger one seems to have closed the app. Choosing a larger one by
  /// hand and loading it clears this.
  private var limitKey: String { "limit.\(model.id)" }

  private func settingsChanged() {
    defaults.set(model.id, forKey: "model")
    defaults.set(context ?? 0, forKey: "contextSize")
    defaults.set(thinking, forKey: "thinking")
    guard launched else { return }
    notice = nil
    speed = nil
    load?.cancel()
    reload()
  }

  /// iOS ends an app that takes too much memory without warning. A load that never finished most likely did, so stay
  /// below that context instead of repeating it on every launch. False when there is no smaller one to try.
  private func recoverFromCrash() -> Bool {
    guard let tried = defaults.object(forKey: "loading") as? Int else { return true }
    defaults.removeObject(forKey: "loading")
    guard let smaller = model.contexts.last(where: { $0 < tried }) else { return false }
    defaults.set(smaller, forKey: limitKey)
    launched = false
    context = nil
    launched = true
    notice = "The app closed while loading a \(tried / 1024)k context, probably out of memory, so Automatic now stays below that. To try again, choose \(tried / 1024)k."
    return true
  }

  private func received(_ event: ModelDownload.Event) {
    switch event {
    case .progress(let id, let fraction):
      if id == model.id, case .downloading = state { state = .downloading(min(fraction, 1)) }
    case .finished(let id, .success):
      if id == model.id { reload() }
    case .finished(let id, .failure(let error)):
      guard id == model.id, case .downloading = state else { return }
      state = .failed(error.localizedDescription)
    }
  }

  private func record(_ usage: Usage) {
    replies += 1
    guard let prefill = usage.prefillSpeed, let decode = usage.decodeSpeed else { return }
    // Getting started takes longer than a few tokens do, so short prompts and replies would make the phone look slow.
    let read = usage.prompt - usage.cached
    speed = PhoneStatus.Speed(
      prefill: read < 500 ? speed?.prefill ?? prefill : prefill,
      decode: usage.completion < 50 ? speed?.decode ?? decode : decode)
  }

  private func status() -> PhoneStatus {
    let loaded = PhoneStatus.Model(
      id: model.id, name: model.name, family: "gemma", context: window, output: min(4096, window / 4))
    switch state {
    case .empty: return PhoneStatus(state: .empty, detail: "download a model in the app", thermal: thermal)
    case .downloading(let fraction):
      return PhoneStatus(state: .downloading, detail: "\(Int(fraction * 100))%", model: loaded, thermal: thermal)
    case .loading: return PhoneStatus(state: .loading, model: loaded, thermal: thermal)
    case .ready:
      return PhoneStatus(
        state: .ready, model: loaded, speed: speed, thermal: thermal, memory: Int(os_proc_available_memory()))
    case .failed(let message): return PhoneStatus(state: .failed, detail: message, model: loaded, thermal: thermal)
    }
  }

  var thermal: String {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: return "cool"
    case .fair: return "warm"
    case .serious: return "hot, running slower"
    case .critical: return "too hot"
    @unknown default: return "unknown"
    }
  }

  var freeMemory: String {
    ByteCountFormatter.string(fromByteCount: Int64(os_proc_available_memory()), countStyle: .memory)
  }
}

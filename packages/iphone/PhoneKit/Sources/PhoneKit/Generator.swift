import Foundation

public struct Usage: Sendable, Equatable {
  /// Everything the model read, including what it still had from the previous request.
  public var prompt: Int
  public var cached: Int
  public var completion: Int
  public var prefillSpeed: Double?
  public var decodeSpeed: Double?

  public init(prompt: Int, cached: Int, completion: Int, prefillSpeed: Double? = nil, decodeSpeed: Double? = nil) {
    self.prompt = prompt
    self.cached = cached
    self.completion = completion
    self.prefillSpeed = prefillSpeed
    self.decodeSpeed = decodeSpeed
  }
}

public enum GenerationEvent: Sendable, Equatable {
  case reasoning(String)
  case text(String)
  case call(FunctionCall)
  /// Ends every successful generation. `truncated` when the context window or the output limit cut the reply off.
  case done(Usage, truncated: Bool)
}

/// A loaded model.
public protocol PhoneEngine: Sendable {
  /// Starts a conversation. The engine holds one at a time, so the previous one must be closed first.
  func start(_ preface: Preface, history: [Turn]) async throws -> any PhoneChat
}

/// A conversation whose tokens the model has already processed.
public protocol PhoneChat: Sendable {
  /// Adds `turns` to the conversation and generates one reply, to the last of them.
  func send(_ turns: [Turn], maxOutputTokens: Int?) -> AsyncThrowingStream<GenerationEvent, Error>
  func close()
}

/// Runs one request at a time and keeps the last conversation open. An agent sends its whole history with every step, so
/// a step that continues that conversation only has to process what is new: the difference between reading a few hundred
/// tokens and reading all of them again.
public actor Generator {
  private struct Live {
    let preface: Preface
    let turns: [Turn]
    let chat: any PhoneChat

    /// What `prompt` adds to this conversation, or nil if it isn't a continuation of it.
    func additions(in prompt: Prompt) -> [Turn]? {
      guard preface == prompt.preface, prompt.turns.starts(with: turns) else { return nil }
      let added = Array(prompt.turns.dropFirst(turns.count))
      return added.contains { if case .assistant = $0 { true } else { false } } ? nil : added
    }
  }

  private var engine: (any PhoneEngine)?
  private var live: Live?
  private var busy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  public init() {}

  /// Swaps the model, once any running request has ended.
  public func use(_ engine: (any PhoneEngine)?) async {
    await acquire()
    defer { release() }
    closeLive()
    self.engine = engine
  }

  public func generate(_ prompt: Prompt, emit: (GenerationEvent) async throws -> Void) async throws {
    await acquire()
    defer { release() }
    try Task.checkCancellation()
    guard let engine else { throw PhoneError.notReady("The iPhone app has no model loaded yet.") }
    guard let last = prompt.turns.last else { throw PhoneError.invalid("The request has no messages.") }
    if case .assistant = last { throw PhoneError.invalid("The last message must come from the user or a tool.") }

    let chat: any PhoneChat
    let new: [Turn]
    if let live, let added = live.additions(in: prompt) {
      chat = live.chat
      new = added
      self.live = nil
    } else {
      closeLive()
      chat = try await engine.start(prompt.preface, history: Array(prompt.turns.dropLast()))
      new = [last]
    }

    var text = ""
    var calls: [FunctionCall] = []
    var finished = false
    var reusable = true
    do {
      for try await event in chat.send(new, maxOutputTokens: prompt.maxOutputTokens) {
        switch event {
        case .text(let chunk): text += chunk
        case .call(let call): calls.append(call)
        case .reasoning: break
        case .done(_, let truncated):
          finished = true
          reusable = !truncated
        }
        try await emit(event)
      }
      // A cancelled task ends the stream early instead of throwing.
      try Task.checkCancellation()
      if !finished { throw PhoneError.engine("The model stopped without finishing its reply.") }
    } catch {
      chat.close()
      throw error
    }

    let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard reusable, !(reply.isEmpty && calls.isEmpty) else { return chat.close() }
    live = Live(preface: prompt.preface, turns: prompt.turns + [.assistant(reply, calls)], chat: chat)
  }

  private func closeLive() {
    live?.chat.close()
    live = nil
  }

  private func acquire() async {
    guard busy else {
      busy = true
      return
    }
    await withCheckedContinuation { waiting.append($0) }
  }

  private func release() {
    guard !waiting.isEmpty else {
      busy = false
      return
    }
    waiting.removeFirst().resume()
  }
}

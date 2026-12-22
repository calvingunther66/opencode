import Foundation
import LiteRTLM
import PhoneKit

/// Runs a model with LiteRT-LM on the GPU.
final class LiteRTEngine: PhoneEngine, @unchecked Sendable {
  private let engine: Engine
  private let context: Int
  private let thinking: Bool

  init(model: PhoneModel, context: Int, thinking: Bool) async throws {
    // Benchmark numbers are how the runtime reports token counts and speeds.
    ExperimentalFlags.optIntoExperimentalAPIs()
    ExperimentalFlags.enableBenchmark = true
    // Keep the model's thoughts in the open conversation. Gemma expects them to stay between tool calls. Taking them out
    // also makes the runtime go through the whole conversation again after each reply, for which it needs about 8 KB per
    // character of tool output: enough for iOS to end the app at 87,000 tokens.
    ExperimentalFlags.filterChannelContentFromKvCache = false
    try FileManager.default.createDirectory(at: PhoneModel.cache, withIntermediateDirectories: true)
    engine = Engine(
      engineConfig: try EngineConfig(
        modelPath: model.file.path, backend: .gpu, maxNumTokens: context, cacheDir: PhoneModel.cache.path,
        // Multi-token prediction: a small drafter in the model file guesses ahead and the model checks its guesses
        // together. The output is the same, and Google measured about twice the speed on code.
        speculativeDecodingConfig: SpeculativeDecodingConfig(mode: model.draftsIfAble ? .adaptive : .on)))
    self.context = context
    self.thinking = thinking
    try await engine.initialize()
  }

  func warmUp() async throws {
    let chat = try await start(Preface(), history: [])
    defer { chat.close() }
    for try await _ in chat.send([.user("Hi")], maxOutputTokens: 1) {}
  }

  func start(_ preface: Preface, history: [Turn]) async throws -> any PhoneChat {
    let sampler = try preface.temperature.map {
      try SamplerConfig(topK: 64, topP: Float(preface.topP ?? 0.95), temperature: Float($0))
    }
    do {
      let conversation = try await engine.createConversation(
        with: ConversationConfig(
          systemMessage: preface.system.isEmpty ? nil : Message(preface.system, role: .system),
          initialMessages: history.map(message),
          tools: preface.tools.map(RemoteTool.init),
          samplerConfig: sampler,
          thinkingConfig: ThinkingConfig(enableThinking: thinking, thinkingTokenBudget: thinking ? 1024 : 0),
          // OpenCode runs the tools on the Mac, so calls go back to it.
          automaticToolCalling: false))
      return LiteRTChat(conversation: conversation, context: context)
    } catch {
      throw phoneError(error)
    }
  }
}

/// A tool that only exists on the Mac. The phone describes it to the model and never runs it.
private struct RemoteTool: ToolProtocol {
  let spec: ToolSpec

  func getToolDescriptionJsonString() -> String { spec.description }

  func execute(arguments: [String: Any]) async throws -> Any {
    throw PhoneError.engine("\(spec.name) runs on the Mac.")
  }
}

private final class LiteRTChat: PhoneChat, @unchecked Sendable {
  private let conversation: Conversation
  private let context: Int

  init(conversation: Conversation, context: Int) {
    self.conversation = conversation
    self.context = context
  }

  func close() { conversation.close() }

  func send(_ turns: [Turn], maxOutputTokens: Int?) -> AsyncThrowingStream<GenerationEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          let cached = (try? conversation.getTokenCount()) ?? 0
          // The runtime always replies, so a turn that waits for the next one gets a single token that nobody sees.
          for turn in turns.dropLast() {
            let ignored = conversation.sendMessageStream(
              message(turn), maxOutputTokens: 1,
              thinkingConfig: ThinkingConfig(enableThinking: false, thinkingTokenBudget: 0))
            for try await _ in ignored {}
          }
          let held = turns.count == 1 ? cached : (try? conversation.getTokenCount()) ?? cached
          var prompt = held
          var reading: BenchmarkInfo?
          var reason: String?
          var calledTools = false
          for try await chunk in conversation.sendMessageStream(
            message(turns[turns.count - 1]), maxOutputTokens: maxOutputTokens)
          {
            // The first token means the prompt has been read, so its size is known.
            if reading == nil {
              reading = try? conversation.getBenchmarkInfo()
              prompt = held + (reading?.lastPrefillTokenCount ?? 0)
              // Refuse a reply that may not fit, as other servers do. OpenCode then compacts the session, or asks for
              // its summary again with less to read.
              if let maxOutputTokens, prompt + maxOutputTokens > context {
                try? conversation.cancel()
                throw PhoneError.contextOverflow(full)
              }
            }
            if let thought = chunk.channels["thought"], !thought.isEmpty { continuation.yield(.reasoning(thought)) }
            // Gemma sometimes closes a thinking channel it never opened, and the runtime passes the marker on as text.
            let text = chunk.toString.replacingOccurrences(of: "<channel|>", with: "")
            if !text.isEmpty { continuation.yield(.text(text)) }
            for call in chunk.toolCalls {
              calledTools = true
              continuation.yield(
                .call(
                  FunctionCall(
                    id: "call_" + UUID().uuidString.lowercased(), name: call.name,
                    arguments: JSON(foundation: call.arguments))))
            }
            reason = chunk.finishReason ?? reason
          }
          // The runtime gives no finish reason when a reply ends in tool calls.
          if !Task.isCancelled && (reason != nil || calledTools) {
            let writing = try? conversation.getBenchmarkInfo()
            let usage = Usage(
              prompt: prompt, cached: cached, completion: writing?.lastDecodeTokenCount ?? 0,
              prefillSpeed: reading?.lastPrefillTokensPerSecond,
              decodeSpeed: writing?.lastDecodeTokensPerSecond)
            // "max_tokens" only means the context window is full; a reply cut off by its own limit says "stop".
            let hitLimit = maxOutputTokens.map { usage.completion >= $0 } ?? false
            continuation.yield(.done(usage, truncated: reason == "max_tokens" || hitLimit))
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: phoneError(error))
        }
      }
      continuation.onTermination = { reason in
        guard case .cancelled = reason else { return }
        try? self.conversation.cancel()
        task.cancel()
      }
    }
  }
}

private func message(_ turn: Turn) -> Message {
  switch turn {
  case .user(let text):
    return Message(text)
  case .assistant(let text, let calls):
    return Message(
      contents: text.isEmpty ? [] : [.text(text)], role: .model,
      toolCalls: calls.map {
        ToolCall(name: $0.name, id: $0.id, arguments: $0.arguments.foundation as? [String: Any] ?? [:])
      })
  case .results(let results):
    return Message(contents: results.map { .toolResponse(name: $0.name, response: $0.content, id: "") }, role: .tool)
  }
}

/// OpenCode compacts the session when it hears the context is full, so that failure has to be told apart.
private func phoneError(_ error: Error) -> Error {
  if error is CancellationError || error is PhoneError { return error }
  let text = String(describing: error)
  let overflow = ["too long", "number of tokens", "context window"].contains {
    text.localizedCaseInsensitiveContains($0)
  }
  return overflow ? PhoneError.contextOverflow(full) : PhoneError.engine(text)
}

private let full = "The conversation no longer fits the model's context window on the iPhone."

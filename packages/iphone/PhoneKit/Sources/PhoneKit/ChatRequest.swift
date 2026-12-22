import Foundation

/// The body of `POST /v1/chat/completions`, as far as the phone supports it.
struct ChatRequest: Decodable {
  struct Part: Decodable {
    let type: String
    let text: String?
  }

  enum Content: Decodable {
    case text(String)
    case parts([Part])

    init(from decoder: Decoder) throws {
      let container = try decoder.singleValueContainer()
      if let text = try? container.decode(String.self) {
        self = .text(text)
      } else {
        self = .parts(try container.decode([Part].self))
      }
    }
  }

  struct Call: Decodable {
    struct Function: Decodable {
      let name: String
      let arguments: String
    }
    let id: String
    let function: Function
  }

  struct Message: Decodable {
    let role: String
    let content: Content?
    let tool_calls: [Call]?
    let tool_call_id: String?
  }

  struct Tool: Decodable {
    let function: JSON
  }

  struct StreamOptions: Decodable {
    let include_usage: Bool?
  }

  let model: String?
  let messages: [Message]
  let tools: [Tool]?
  let stream: Bool?
  let stream_options: StreamOptions?
  let max_tokens: Int?
  let max_completion_tokens: Int?
  let temperature: Double?
  let top_p: Double?

  func prompt() throws -> Prompt {
    let tools = try (self.tools ?? []).map { tool in
      guard case .object(let function) = tool.function, case .string(let name)? = function["name"] else {
        throw PhoneError.invalid("Every tool needs a name.")
      }
      let kept = function.filter { ["name", "description", "parameters"].contains($0.key) }
      return ToolSpec(name: name, description: JSON.object(kept).text)
    }
    let isInstructions = { (message: Message) in message.role == "system" || message.role == "developer" }
    let system = try messages.prefix(while: isInstructions).map(text)
    var turns: [Turn] = []
    var names: [String: String] = [:]
    for message in messages.drop(while: isInstructions) {
      let text = try text(message)
      switch message.role {
      case "assistant":
        let calls = try (message.tool_calls ?? []).map { call in
          names[call.id] = call.function.name
          let arguments = call.function.arguments.isEmpty ? "{}" : call.function.arguments
          guard let arguments = JSON(text: arguments), case .object = arguments else {
            throw PhoneError.invalid("The arguments of \(call.function.name) aren't a JSON object.")
          }
          return FunctionCall(id: call.id, name: call.function.name, arguments: arguments)
        }
        if text.isEmpty && calls.isEmpty { continue }
        turns.append(.assistant(text, calls))
      case "tool":
        guard let id = message.tool_call_id, let name = names[id] else {
          throw PhoneError.invalid("A tool result has no matching tool call.")
        }
        let result = FunctionResult(name: name, content: text)
        if case .results(let previous)? = turns.last {
          turns[turns.count - 1] = .results(previous + [result])
        } else {
          turns.append(.results([result]))
        }
      default:
        // Gemma's template wants the sides to alternate, and has no place for instructions after the first message.
        if case .user(let previous)? = turns.last {
          turns[turns.count - 1] = .user(previous + "\n\n" + text)
        } else {
          turns.append(.user(text))
        }
      }
    }
    return Prompt(
      preface: Preface(
        system: system.filter { !$0.isEmpty }.joined(separator: "\n\n"), tools: tools, temperature: temperature,
        topP: top_p),
      turns: turns,
      maxOutputTokens: max_completion_tokens ?? max_tokens)
  }

  /// Text is trimmed because clients trim it too, and a stray newline would hide that a conversation continues.
  private func text(_ message: Message) throws -> String {
    switch message.content {
    case nil: return ""
    case .text(let text)?: return text.trimmingCharacters(in: .whitespacesAndNewlines)
    case .parts(let parts)?:
      return try parts.map { part in
        guard part.type == "text", let text = part.text else {
          throw PhoneError.invalid("The iPhone app only takes text, not \(part.type).")
        }
        return text
      }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }
}

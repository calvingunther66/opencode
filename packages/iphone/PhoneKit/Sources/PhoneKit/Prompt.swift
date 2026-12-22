import Foundation

public struct ToolSpec: Sendable, Equatable {
  public let name: String
  /// `{"name", "description", "parameters"}` as JSON text.
  public let description: String
}

public struct FunctionCall: Sendable {
  public let id: String
  public let name: String
  public let arguments: JSON

  public init(id: String, name: String, arguments: JSON) {
    self.id = id
    self.name = name
    self.arguments = arguments
  }
}

extension FunctionCall: Equatable {
  /// IDs only pair calls with results. The model never sees them, so they don't make two calls different.
  public static func == (left: Self, right: Self) -> Bool {
    left.name == right.name && left.arguments == right.arguments
  }
}

public struct FunctionResult: Sendable, Equatable {
  public let name: String
  public let content: String
}

/// What one side adds to the conversation before the other answers.
public enum Turn: Sendable, Equatable {
  case user(String)
  case assistant(String, [FunctionCall])
  /// The results of every call the assistant made in its turn.
  case results([FunctionResult])
}

/// The part of a request that stays the same across a session's steps.
public struct Preface: Sendable, Equatable {
  public var system: String
  public var tools: [ToolSpec]
  public var temperature: Double?
  public var topP: Double?

  public init(system: String = "", tools: [ToolSpec] = [], temperature: Double? = nil, topP: Double? = nil) {
    self.system = system
    self.tools = tools
    self.temperature = temperature
    self.topP = topP
  }
}

public struct Prompt: Sendable, Equatable {
  public var preface: Preface
  public var turns: [Turn]
  public var maxOutputTokens: Int?
}

public enum PhoneError: Error, Equatable {
  case invalid(String)
  case notReady(String)
  case contextOverflow(String)
  case engine(String)
}

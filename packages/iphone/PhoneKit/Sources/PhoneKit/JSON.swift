import Foundation

/// A JSON value. Tool schemas and arguments pass through the phone without it knowing their shape.
public enum JSON: Sendable, Equatable, Codable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([JSON])
  case object([String: JSON])

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSON].self) {
      self = .array(value)
    } else {
      self = .object(try container.decode([String: JSON].self))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .number(let value):
      // Whole numbers stay whole: a model shown `5.0` for an integer parameter tends to write it back that way.
      if let whole = Int64(exactly: value) { try container.encode(whole) } else { try container.encode(value) }
    case .string(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }

  /// Keys are sorted, so the same value always reads the same to the model.
  public var text: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
  }

  public init?(text: String) {
    guard let value = try? JSONDecoder().decode(JSON.self, from: Data(text.utf8)) else { return nil }
    self = value
  }

  /// The value as Foundation objects, as `JSONSerialization` makes them.
  public var foundation: Any {
    switch self {
    case .null: return NSNull()
    case .bool(let value): return value
    case .number(let value): return Int(exactly: value) ?? value
    case .string(let value): return value
    case .array(let value): return value.map(\.foundation)
    case .object(let value): return value.mapValues(\.foundation)
    }
  }

  /// Reads Foundation objects from `JSONSerialization`; anything that isn't JSON becomes null.
  public init(foundation value: Any) {
    guard JSONSerialization.isValidJSONObject([value]),
      let data = try? JSONSerialization.data(withJSONObject: [value]),
      let wrapped = try? JSONDecoder().decode([JSON].self, from: data)
    else {
      self = .null
      return
    }
    self = wrapped[0]
  }
}

import Foundation
import Network
import Testing

@testable import PhoneKit

/// Plays back replies and records what the server asked of it, in place of a multi-gigabyte model.
final class ScriptedEngine: PhoneEngine, @unchecked Sendable {
  struct Start: Equatable {
    let system: String
    let history: [Turn]
  }

  private let lock = NSLock()
  private var replies: [[GenerationEvent]]
  private var _starts: [Start] = []
  private var _sent: [[Turn]] = []
  private var _closed = 0
  let hangs: Bool

  init(_ replies: [[GenerationEvent]], hangs: Bool = false) {
    self.replies = replies
    self.hangs = hangs
  }

  var starts: [Start] { lock.withLock { _starts } }
  var sent: [[Turn]] { lock.withLock { _sent } }
  var closed: Int { lock.withLock { _closed } }

  func start(_ preface: Preface, history: [Turn]) async throws -> any PhoneChat {
    lock.withLock { _starts.append(Start(system: preface.system, history: history)) }
    return Chat(engine: self)
  }

  struct Chat: PhoneChat {
    let engine: ScriptedEngine

    func send(_ turns: [Turn], maxOutputTokens: Int?) -> AsyncThrowingStream<GenerationEvent, Error> {
      let events = engine.lock.withLock {
        engine._sent.append(turns)
        return engine.replies.isEmpty ? [] : engine.replies.removeFirst()
      }
      return AsyncThrowingStream { continuation in
        for event in events { continuation.yield(event) }
        if !engine.hangs { continuation.finish() }
      }
    }

    func close() { engine.lock.withLock { engine._closed += 1 } }
  }
}

let done = GenerationEvent.done(Usage(prompt: 100, cached: 40, completion: 7), truncated: false)
let model = PhoneStatus.Model(id: "gemma-4-e4b", name: "Gemma 4 E4B", family: "gemma", context: 32768, output: 4096)

func withServer(_ engine: ScriptedEngine?, patience: Duration = .seconds(15), _ body: (URL) async throws -> Void)
  async throws
{
  let generator = Generator()
  await generator.use(engine)
  let phone = PhoneServer(generator: generator, patience: patience) {
    PhoneStatus(state: .ready, model: model, thermal: "nominal")
  }
  let server = HTTPServer(port: 0) { await phone.handle($0, $1) }
  let port = try await server.start()
  do {
    try await body(URL(string: "http://127.0.0.1:\(port)")!)
  } catch {
    await server.stop()
    throw error
  }
  await server.stop()
}

func post(_ url: URL, _ body: String, headers: [String: String] = [:]) async throws -> (Int, String) {
  var request = URLRequest(url: url.appending(path: "/v1/chat/completions"))
  request.httpMethod = "POST"
  request.httpBody = Data(body.utf8)
  for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
  let (data, response) = try await URLSession.shared.data(for: request)
  return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
}

func events(_ body: String) -> [JSON] {
  body.components(separatedBy: "\n\n").compactMap { JSON(text: String($0.dropFirst("data: ".count))) }
}

extension JSON {
  subscript(_ key: String) -> JSON? {
    if case .object(let fields) = self { return fields[key] }
    return nil
  }
  subscript(_ index: Int) -> JSON? {
    if case .array(let items) = self, items.indices.contains(index) { return items[index] }
    return nil
  }
}

@Test func streamsTextToolCallsAndUsage() async throws {
  let call = FunctionCall(
    id: "call_1", name: "read", arguments: .object(["path": .string("a.ts"), "limit": .number(5)]))
  try await withServer(ScriptedEngine([[.reasoning("hm"), .text("Let me "), .text("look."), .call(call), done]])) {
    url in
    let (status, body) = try await post(
      url,
      #"{"model":"gemma-4-e4b","stream":true,"stream_options":{"include_usage":true},"messages":[{"role":"user","content":"hi"}]}"#
    )
    #expect(status == 200)
    #expect(body.hasSuffix("data: [DONE]\n\n"))
    let choices = events(body).compactMap { $0["choices"]?[0] }
    #expect(choices[0]["delta"]?["reasoning_content"] == .string("hm"))
    #expect(choices[1]["delta"]?["content"] == .string("Let me "))
    let sent = choices[3]["delta"]?["tool_calls"]?[0]
    #expect(sent?["index"] == .number(0))
    #expect(sent?["id"] == .string("call_1"))
    #expect(sent?["function"]?["arguments"] == .string(#"{"limit":5,"path":"a.ts"}"#))
    #expect(choices[4]["finish_reason"] == .string("tool_calls"))
    let usage = events(body).last?["usage"]
    #expect(usage?["prompt_tokens"] == .number(100))
    #expect(usage?["prompt_tokens_details"]?["cached_tokens"] == .number(40))
  }
}

@Test func continuesTheOpenConversationForTheNextStep() async throws {
  let call = FunctionCall(id: "call_1", name: "read", arguments: .object(["path": .string("a.ts")]))
  let looking: [GenerationEvent] = [.text("Looking.\n"), .call(call), done]
  let engine = ScriptedEngine([looking, looking, [.text("Done."), done]])
  try await withServer(engine) { url in
    // OpenCode sends the arguments back as it stored them, with its own spacing.
    let step = #"""
      {"role":"assistant","content":"Looking.","tool_calls":[{"id":"call_1","type":"function","function":{"name":"read","arguments":"{ \"path\": \"a.ts\" }"}}]},
      {"role":"tool","tool_call_id":"call_1","content":"let x = 1"}
      """#
    let first = #"{"role":"system","content":"Be brief."},{"role":"user","content":"Fix a.ts"}"#
    _ = try await post(url, #"{"messages":[\#(first)]}"#)
    _ = try await post(url, #"{"messages":[\#(first),\#(step)]}"#)
    // A message typed while the model works arrives together with the tool's result.
    let (status, body) = try await post(
      url, #"{"messages":[\#(first),\#(step),\#(step),{"role":"user","content":"And b.ts"}]}"#)
    #expect(status == 200)
    #expect(JSON(text: body)?["choices"]?[0]?["message"]?["content"] == .string("Done."))
  }
  let results = Turn.results([FunctionResult(name: "read", content: "let x = 1")])
  #expect(engine.starts == [.init(system: "Be brief.", history: [])])
  #expect(engine.sent == [[.user("Fix a.ts")], [results], [results, .user("And b.ts")]])
}

@Test func startsOverWhenTheHistoryChanged() async throws {
  let engine = ScriptedEngine([[.text("One."), done], [.text("Two."), done]])
  try await withServer(engine) { url in
    _ = try await post(url, #"{"messages":[{"role":"user","content":"a"}]}"#)
    _ = try await post(
      url,
      #"{"messages":[{"role":"user","content":"b"},{"role":"assistant","content":"One."},{"role":"user","content":"c"}]}"#
    )
  }
  #expect(engine.starts.count == 2)
  #expect(engine.starts[1].history == [.user("b"), .assistant("One.", [])])
  #expect(engine.closed == 1)
}

@Test func stopsGeneratingWhenTheClientLeaves() async throws {
  let engine = ScriptedEngine([[.text("Never ends")]], hangs: true)
  try await withServer(engine) { url in
    let request = Task { try await post(url, #"{"stream":true,"messages":[{"role":"user","content":"a"}]}"#) }
    while engine.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    request.cancel()
    _ = try? await request.value
    let deadline = ContinuousClock.now + .seconds(10)
    while engine.closed == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(engine.closed == 1)
  }
}

@Test func startsTheReplyWhileTheModelIsStillReading() async throws {
  try await withServer(ScriptedEngine([[]], hangs: true), patience: .milliseconds(10)) { url in
    // URLSession holds a response back until its body starts, so this reads the connection itself.
    let connection = NWConnection(
      host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(url.port!))!, using: .tcp)
    connection.start(queue: .global())
    defer { connection.cancel() }
    let body = #"{"stream":true,"messages":[{"role":"user","content":"a"}]}"#
    let request = "POST /v1/chat/completions HTTP/1.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    connection.send(content: Data(request.utf8), completion: .idempotent)
    let head = await withCheckedContinuation { continuation in
      connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
        continuation.resume(returning: String(decoding: data ?? Data(), as: UTF8.self))
      }
    }
    #expect(head.hasPrefix("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream"))
  }
}

@Test func reportsProblemsWithAStatus() async throws {
  try await withServer(nil) { url in
    let (status, body) = try await post(url, #"{"messages":[{"role":"user","content":"a"}]}"#)
    #expect(status == 503)
    #expect(JSON(text: body)?["error"]?["code"] == .string("model_not_ready"))
  }
  try await withServer(ScriptedEngine([])) { url in
    let image = #"{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:"}}]}]}"#
    let unsupported = try await post(url, image).0
    let malformed = try await post(url, "nonsense").0
    let fromBrowser = try await post(url, #"{"messages":[]}"#, headers: ["Origin": "https://example.com"]).0
    #expect(unsupported == 400)
    #expect(malformed == 400)
    #expect(fromBrowser == 403)
  }
}

@Test func servesStatusInTheShapeOpenCodeReads() async throws {
  try await withServer(nil) { url in
    let (data, _) = try await URLSession.shared.data(from: url.appending(path: "/status"))
    #expect(
      String(decoding: data, as: UTF8.self)
        == #"{"model":{"context":32768,"family":"gemma","id":"gemma-4-e4b","name":"Gemma 4 E4B","output":4096},"state":"ready","thermal":"nominal"}"#
    )
  }
}

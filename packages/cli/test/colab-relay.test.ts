import { describe, expect } from "bun:test"
import { Global } from "@opencode/util/global"
import { NodeServices } from "@effect/platform-node"
import { Effect, FileSystem, Layer } from "effect"
import path from "node:path"
import { WebSocket } from "ws"
import { ColabRelay } from "../src/services/colab-relay"
import { tmpdirScoped } from "../../core/test/fixture/tmpdir"
import { it } from "../../core/test/lib/effect"

const key = "secret-key"
const ready = {
  state: "ready",
  gpu: { name: "NVIDIA RTX PRO 6000 Blackwell", memory: 102_641_958_912 },
  model: { id: "qwen", name: "Qwen", family: "qwen", context: 262_144, output: 32_768 },
}

type Received = { readonly id: number; readonly body: string } | { readonly type: "cancel"; readonly id: number }

/** Speaks the notebook's side of the protocol. */
const notebook = Effect.fnUntraced(function* (port: number, authorization = `Bearer ${key}`) {
  const socket = new WebSocket(`ws://127.0.0.1:${port}`, { headers: { authorization } })
  const received: Received[] = []
  const waiting: ((frame: Received) => void)[] = []
  const closed = Promise.withResolvers<number>()
  socket.on("message", (data: Buffer, binary) => {
    const frame = binary ? { id: data.readUInt32BE(0), body: data.subarray(4).toString() } : JSON.parse(data.toString())
    const next = waiting.shift()
    if (next) return next(frame)
    received.push(frame)
  })
  socket.on("close", (code) => closed.resolve(code))
  socket.on("error", () => {})
  yield* Effect.addFinalizer(() => Effect.sync(() => socket.terminate()))
  return {
    socket,
    opened: Effect.callback<void>((resume) => void socket.on("open", () => resume(Effect.void))),
    closed: Effect.promise(() => closed.promise),
    send: (frame: object) => socket.send(JSON.stringify(frame)),
    chunk: (id: number, bytes: Uint8Array) => {
      const head = Buffer.alloc(4)
      head.writeUInt32BE(id)
      socket.send(Buffer.concat([head, bytes]))
    },
    next: Effect.promise(() => {
      const frame = received.shift()
      if (frame) return Promise.resolve(frame)
      return new Promise<Received>((resolve) => waiting.push(resolve))
    }),
  }
})

const status = (port: number) =>
  Effect.promise(async () => (await fetch(`http://127.0.0.1:${port}/status`)).json() as Promise<{ state: string }>)

const until = (port: number, state: string) =>
  status(port).pipe(Effect.repeat({ until: (current) => current.state === state }), Effect.timeout("10 seconds"))

const chat = (port: number, init?: RequestInit) =>
  fetch(`http://127.0.0.1:${port}/v1/chat/completions`, { method: "POST", body: `{"stream":true}`, ...init })

const connected = Effect.fnUntraced(function* (options?: { readonly reconnectWindow: number }) {
  const relay = yield* ColabRelay.serve({ key, port: 0, ...options })
  const colab = yield* notebook(relay.notebookPort)
  yield* colab.opened
  colab.send({ type: "status", status: ready })
  yield* until(relay.port, "ready")
  return { relay, colab }
})

describe("ColabRelay.serve", () => {
  it.live("streams a reply back as the notebook sends it", () =>
    Effect.gen(function* () {
      const { relay, colab } = yield* connected()
      const pending = chat(relay.port)
      const request = yield* colab.next
      expect(request).toEqual({ id: request.id, body: `{"stream":true}` })
      colab.send({ type: "head", id: request.id, status: 200, contentType: "text/event-stream" })
      const response = yield* Effect.promise(() => pending)
      expect(response.headers.get("content-type")).toBe("text/event-stream")
      const reader = response.body!.getReader()
      // A character split across frames, as vLLM's chunks can be.
      const bytes = Buffer.from("data: é\n\n")
      colab.chunk(request.id, bytes.subarray(0, 7))
      expect((yield* Effect.promise(() => reader.read())).value).toEqual(new Uint8Array(bytes.subarray(0, 7)))
      colab.chunk(request.id, bytes.subarray(7))
      expect((yield* Effect.promise(() => reader.read())).value).toEqual(new Uint8Array(bytes.subarray(7)))
      colab.send({ type: "end", id: request.id })
      expect((yield* Effect.promise(() => reader.read())).done).toBe(true)
    }),
  )

  it.live("keeps concurrent replies apart", () =>
    Effect.gen(function* () {
      const { relay, colab } = yield* connected()
      const replies = ["one", "two"].map((body) => chat(relay.port, { body }).then((response) => response.text()))
      const requests = [yield* colab.next, yield* colab.next]
      for (const request of requests)
        colab.send({ type: "head", id: request.id, status: 200, contentType: "text/plain" })
      for (const request of requests.toReversed()) {
        if ("body" in request) colab.chunk(request.id, Buffer.from(`re: ${request.body}`))
        colab.send({ type: "end", id: request.id })
      }
      expect(yield* Effect.promise(() => Promise.all(replies))).toEqual(["re: one", "re: two"])
    }),
  )

  it.live("tells the notebook to stop when the request is cancelled", () =>
    Effect.gen(function* () {
      const { relay, colab } = yield* connected()
      const abort = new AbortController()
      const pending = chat(relay.port, { signal: abort.signal }).catch(() => undefined)
      const request = yield* colab.next
      abort.abort()
      expect(yield* colab.next).toEqual({ type: "cancel", id: request.id })
      yield* Effect.promise(() => pending)
    }),
  )

  it.live("answers with the reason while no model is ready", () =>
    Effect.gen(function* () {
      const relay = yield* ColabRelay.serve({ key, port: 0 })
      const reason = Effect.promise(async () => {
        const response = await chat(relay.port)
        expect(response.status).toBe(503)
        return ((await response.json()) as { error: { message: string } }).error.message
      })
      expect(yield* reason).toContain("No Colab notebook is connected")
      const colab = yield* notebook(relay.notebookPort)
      yield* colab.opened
      colab.send({ type: "status", status: { state: "starting", detail: "downloading the model, 40%" } })
      yield* until(relay.port, "starting")
      colab.send({ type: "status", status: { state: "failed", detail: "vLLM stopped" } })
      yield* until(relay.port, "failed")
      expect(yield* reason).toContain("vLLM stopped")
      colab.socket.close(1000)
      yield* colab.closed
      expect((yield* status(relay.port)).state).toBe("failed")
    }),
  )

  it.live("fails open requests and keeps the model listed for a while when the connection drops", () =>
    Effect.gen(function* () {
      const { relay, colab } = yield* connected()
      const pending = chat(relay.port)
      yield* colab.next
      colab.socket.terminate()
      expect((yield* Effect.promise(() => pending)).status).toBe(503)
      expect(yield* status(relay.port)).toMatchObject({ state: "reconnecting", model: { id: "qwen" } })
    }),
  )

  it.live("forgets a notebook that said goodbye or stayed away", () =>
    Effect.gen(function* () {
      const stopped = yield* connected()
      stopped.colab.socket.close(1000)
      yield* until(stopped.relay.port, "waiting")
      const lost = yield* connected({ reconnectWindow: 0 })
      lost.colab.socket.terminate()
      yield* until(lost.relay.port, "waiting")
    }),
  )

  it.live("hands over to the newest notebook", () =>
    Effect.gen(function* () {
      const { relay, colab } = yield* connected()
      const next = yield* notebook(relay.notebookPort)
      yield* next.opened
      expect(yield* colab.closed).toBe(ColabRelay.REPLACED)
      expect((yield* status(relay.port)).state).toBe("starting")
    }),
  )

  it.live("turns away a wrong key, and anything that isn't a notebook", () =>
    Effect.gen(function* () {
      const relay = yield* ColabRelay.serve({ key, port: 0 })
      for (const authorization of ["Bearer wrong", ""])
        yield* (yield* notebook(relay.notebookPort, authorization)).closed
      expect((yield* status(relay.port)).state).toBe("waiting")
      // The tunnel exposes this listener, so the model's API must not be on it.
      expect((yield* Effect.promise(() => chat(relay.notebookPort))).status).toBe(404)
    }),
  )

  it.live("refuses requests from web pages", () =>
    Effect.gen(function* () {
      const { relay } = yield* connected()
      const codes = yield* Effect.promise(() =>
        Promise.all([
          chat(relay.port, { headers: { origin: "https://example.com" } }).then((response) => response.status),
          chat(relay.port, { headers: { host: "rebound.example.com" } }).then((response) => response.status),
        ]),
      )
      expect(codes).toEqual([403, 403])
    }),
  )
})

describe("ColabRelay secrets", () => {
  it.live("stores a private secret, replaces it and forgets it", () =>
    Effect.gen(function* () {
      const data = (yield* tmpdirScoped()).path
      yield* Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem
        expect(yield* ColabRelay.read()).toBeUndefined()
        const first = yield* ColabRelay.create()
        expect(yield* ColabRelay.read()).toEqual(first)
        // Windows has no permission bits.
        if (process.platform !== "win32")
          expect((yield* fs.stat(path.join(data, "colab.json"))).mode & 0o777).toBe(0o600)
        const second = yield* ColabRelay.create()
        expect(second.key).not.toBe(first.key)
        expect(second.route).toBe(first.route)
        yield* ColabRelay.remove()
        expect(yield* ColabRelay.read()).toBeUndefined()
      }).pipe(Effect.provide(Layer.merge(Global.layerWith({ data }), NodeServices.layer)))
    }),
  )
})

export * as ColabRelay from "./colab-relay"

import { Colab } from "@opencode/util/colab"
import { Global } from "@opencode/util/global"
import { Effect, FileSystem, Option, Schema } from "effect"
import { createHash, randomBytes, timingSafeEqual } from "node:crypto"
import type { IncomingMessage, Server, ServerResponse } from "node:http"
import type { AddressInfo } from "node:net"
import path from "node:path"
import type { WebSocket } from "ws"
import { RemoteTunnel } from "./remote-tunnel"

// Relays model requests to a Google Colab notebook. Colab has no inbound network, so the notebook dials this machine:
//
//   provider ── 127.0.0.1:41435 ── relay ◄── wss, through the tunnel ── notebook ── vLLM on the GPU
//
// The tunnel reaches a listener of its own that only speaks this protocol, never the OpenCode server. TLS ends in this
// process, so the tunnel's relay sees neither prompts nor the key.
//
// Text frames are JSON control messages and binary frames are a body, after the request's ID in 4 big-endian bytes.
// This side sends a chat request as one binary frame and may cancel it. The notebook answers with a head, body frames
// and an end or error, and reports its status whenever that changes.

/** The route is the unguessable half of the relay's address; the key authenticates the notebook. */
const Config = Schema.Struct({ route: Schema.String, key: Schema.String })
export type Config = typeof Config.Type

const Frame = Schema.Union([
  Schema.Struct({ type: Schema.Literal("status"), status: Colab.Notebook }),
  Schema.Struct({
    type: Schema.Literal("head"),
    id: Schema.Int,
    status: Schema.Int.check(Schema.isBetween({ minimum: 200, maximum: 599 })),
    contentType: Schema.String,
  }),
  Schema.Struct({ type: Schema.Literal("end"), id: Schema.Int }),
  Schema.Struct({ type: Schema.Literal("error"), id: Schema.Int, message: Schema.String }),
])

const decodeConfig = Schema.decodeUnknownOption(Schema.fromJsonString(Config))
const decodeFrame = Schema.decodeUnknownOption(Schema.fromJsonString(Frame))

const PING_INTERVAL = 20_000
/** How long a dropped notebook's model stays listed. Colab's network blips are shorter than this. */
const RECONNECT_WINDOW = 60_000
const MAX_FRAME = 4 * 1024 * 1024
/** Close code that tells a notebook another one took over, so it stops instead of reconnecting. */
export const REPLACED = 4000

const file = Effect.map(Global.Service, (global) => path.join(global.data, "colab.json"))

export const read = Effect.fn("ColabRelay.read")(function* () {
  const fs = yield* FileSystem.FileSystem
  const text = yield* fs.readFileString(yield* file).pipe(Effect.option)
  return Option.getOrUndefined(Option.flatMap(text, decodeConfig))
})

/**
 * Replaces the secret. A running server picks the change up by itself. The address stays, so that a notebook with the old
 * secret is turned away and stops, rather than looking for a computer that seems to be offline.
 */
export const create = Effect.fn("ColabRelay.create")(function* () {
  const fs = yield* FileSystem.FileSystem
  const target = yield* file
  const config: Config = {
    route: (yield* read())?.route ?? `colab-${randomBytes(8).toString("hex")}`,
    key: randomBytes(32).toString("base64url"),
  }
  const temp = `${target}.${process.pid}.tmp`
  yield* fs.makeDirectory(path.dirname(target), { recursive: true })
  yield* fs.writeFileString(temp, JSON.stringify(config, null, 2) + "\n", { mode: 0o600 })
  yield* fs.rename(temp, target)
  return config
})

export const remove = Effect.fn("ColabRelay.remove")(function* () {
  const fs = yield* FileSystem.FileSystem
  yield* fs.remove(yield* file, { force: true })
})

/** Everything the notebook needs, as one string to paste into Colab's Secrets. */
export function secret(url: string, key: string) {
  return `opencode-colab_${Buffer.from(JSON.stringify({ url, key })).toString("base64url")}`
}

/**
 * Serves the relay while a secret exists and policy allows remote access. The loopback port doubles as a lock, so one of
 * several servers owns it.
 */
export const run = (denied: Effect.Effect<string | undefined>) =>
  serveSecret(denied).pipe(Effect.scoped, Effect.andThen(Effect.sleep("5 seconds")), Effect.forever)

const serveSecret = Effect.fnUntraced(function* (denied: Effect.Effect<string | undefined>) {
  const config = yield* read()
  if (config === undefined || (yield* denied) !== undefined) return
  const relay = yield* serve({ key: config.key }).pipe(
    Effect.catch((cause) => Effect.logDebug("the Colab relay is not available", { cause }).pipe(Effect.as(undefined))),
  )
  if (relay === undefined) return
  const tunnel = RemoteTunnel.run({
    route: config.route,
    target: `127.0.0.1:${relay.notebookPort}`,
    onURL: relay.setURL,
    name: "Google Colab",
    remedy: "restart OpenCode",
  }).pipe(Effect.andThen(Effect.never))
  yield* Effect.race(tunnel, changed(config))
})

const changed = Effect.fnUntraced(function* (config: Config) {
  while ((yield* read())?.key === config.key) yield* Effect.sleep("5 seconds")
})

export const serve = Effect.fn("ColabRelay.serve")(function* (options: {
  readonly key: string
  /** Where the provider connects. */
  readonly port?: number
  readonly reconnectWindow?: number
}) {
  const { WebSocketServer } = yield* Effect.promise(() => import("ws"))
  const { createServer } = yield* Effect.promise(() => import("node:http"))
  const pending = new Map<number, ServerResponse>()
  const state = {
    socket: undefined as WebSocket | undefined,
    info: undefined as Colab.Notebook | undefined,
    droppedAt: undefined as number | undefined,
    url: undefined as string | undefined,
    nextID: 0,
  }

  const status = (): Colab.Status => {
    const url = state.url
    if (state.info === undefined) return { state: "waiting", url }
    if (state.droppedAt === undefined || state.info.state === "failed") return { ...state.info, url }
    if (Date.now() - state.droppedAt < (options.reconnectWindow ?? RECONNECT_WINDOW))
      return { ...state.info, state: "reconnecting", url }
    return { state: "waiting", url }
  }

  const attach = (socket: WebSocket) => {
    state.socket?.close(REPLACED, "Another notebook connected with this secret")
    failAll("Another Colab notebook took over.")
    state.socket = socket
    state.info = { state: "starting" }
    state.droppedAt = undefined
    let alive = true
    socket.on("pong", () => {
      alive = true
    })
    const ping = setInterval(() => {
      if (!alive) return socket.terminate()
      alive = false
      socket.ping()
    }, PING_INTERVAL)
    socket.on("error", () => socket.terminate())
    socket.on("message", (data: Buffer, binary) => {
      if (state.socket !== socket) return
      if (binary) {
        if (data.length >= 4) pending.get(data.readUInt32BE(0))?.write(data.subarray(4))
        return
      }
      const frame = Option.getOrUndefined(decodeFrame(data.toString()))
      if (frame === undefined) return
      if (frame.type === "status") {
        state.info = frame.status
        return
      }
      const response = pending.get(frame.id)
      if (response === undefined) return
      if (frame.type === "head") {
        response.writeHead(frame.status, { "content-type": frame.contentType })
        response.flushHeaders()
        return
      }
      pending.delete(frame.id)
      if (frame.type === "end") return void response.end()
      fail(response, frame.message)
    })
    socket.on("close", (code) => {
      clearInterval(ping)
      if (state.socket !== socket) return
      state.socket = undefined
      // A notebook that was stopped says goodbye; anything else is a dropped connection it will try to restore.
      if (code === 1000 && state.info?.state !== "failed") state.info = undefined
      state.droppedAt = Date.now()
      failAll("The connection to the Colab notebook dropped.")
    })
  }

  const failAll = (message: string) => {
    const responses = [...pending.values()]
    pending.clear()
    for (const response of responses) fail(response, message)
  }

  const chat = async (request: IncomingMessage, response: ServerResponse) => {
    const chunks: Buffer[] = []
    for await (const chunk of request) chunks.push(chunk)
    const socket = state.socket
    if (socket === undefined || state.info?.state !== "ready") return fail(response, unavailable(status()))
    state.nextID = (state.nextID + 1) >>> 0
    const id = state.nextID
    pending.set(id, response)
    // The GPU keeps generating for a request nobody reads unless it is told.
    response.on("close", () => {
      if (pending.delete(id)) socket.send(JSON.stringify({ type: "cancel", id }))
    })
    const head = Buffer.alloc(4)
    head.writeUInt32BE(id)
    socket.send(Buffer.concat([head, ...chunks]))
  }

  const api = createServer((request, response) => {
    // Web pages can also send requests to loopback. They carry an Origin, or another Host after DNS rebinding.
    const host = request.headers.host?.replace(/:\d+$/, "")
    if (request.headers.origin !== undefined || (host !== "127.0.0.1" && host !== "localhost"))
      return void response.writeHead(403).end()
    if (request.method === "GET" && request.url === "/status")
      return void response.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(status()))
    if (request.method === "POST" && request.url === "/v1/chat/completions")
      return void chat(request, response).catch(() => response.destroy())
    response.writeHead(404).end()
  })

  const sockets = new WebSocketServer({ noServer: true, maxPayload: MAX_FRAME })
  const notebooks = createServer((_, response) => void response.writeHead(404).end())
  const expected = digest(`Bearer ${options.key}`)
  notebooks.on("upgrade", (request, socket, head) => {
    socket.on("error", () => socket.destroy())
    if (!timingSafeEqual(digest(request.headers.authorization ?? ""), expected))
      return void socket.end("HTTP/1.1 401 Unauthorized\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
    sockets.handleUpgrade(request, socket, head, attach)
  })

  yield* Effect.addFinalizer(() =>
    Effect.sync(() => {
      const socket = state.socket
      state.socket = undefined
      failAll("OpenCode is shutting down.")
      socket?.terminate()
      for (const server of [api, notebooks]) {
        server.close()
        server.closeAllConnections()
      }
    }),
  )
  return {
    port: yield* listen(api, options.port ?? Colab.port),
    notebookPort: yield* listen(notebooks, 0),
    setURL: (url: string | undefined) => {
      state.url = url
    },
  }
})

function listen(server: Server, port: number) {
  return Effect.callback<number, Error>((resume) => {
    server.once("error", (error) => resume(Effect.fail(error)))
    server.listen(port, "127.0.0.1", () => resume(Effect.succeed((server.address() as AddressInfo).port)))
  })
}

function digest(value: string) {
  return createHash("sha256").update(value).digest()
}

function unavailable(status: Colab.Status) {
  if (status.state === "reconnecting") return "The Colab notebook lost its connection and is reconnecting."
  if (status.state === "starting") return `The Colab notebook isn't ready yet: ${status.detail ?? "starting"}.`
  if (status.state === "failed") return `The Colab notebook failed: ${status.detail ?? "see its output"}.`
  return "No Colab notebook is connected. Run the notebook, or check it with `opencode colab`."
}

// A 503 is retried, which rides out a short drop. Once part of a reply is out, only breaking it off says it failed.
function fail(response: ServerResponse, message: string) {
  if (response.headersSent) return void response.destroy()
  response
    .writeHead(503, { "content-type": "application/json" })
    .end(JSON.stringify({ error: { message, type: "colab_unavailable" } }))
}

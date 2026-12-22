export * as IPhone from "./iphone.js"

import { Effect, Schema } from "effect"
import type { AddressInfo, Socket } from "node:net"
import { Usbmux } from "./usbmux.js"

/** Where the iPhone app listens, on the phone's loopback. Keep in sync with `PhoneServer.port` in packages/iphone. */
export const port = 41434

/** `GET /status` from the iPhone app. */
export const Status = Schema.Struct({
  state: Schema.Literals(["empty", "downloading", "loading", "ready", "failed"]),
  detail: Schema.optional(Schema.String),
  model: Schema.optional(
    Schema.Struct({
      id: Schema.String,
      name: Schema.String,
      family: Schema.String,
      context: Schema.Int,
      output: Schema.Int,
    }),
  ),
  speed: Schema.optional(Schema.Struct({ prefill: Schema.Number, decode: Schema.Number })),
  thermal: Schema.String,
  /** Bytes the app can still allocate before iOS ends it. */
  memory: Schema.optional(Schema.Int),
})
export type Status = typeof Status.Type

/** A request that can't reach the phone gets this from the tunnel, so the reason shows wherever the request was made. */
export const Unreachable = Schema.Struct({ error: Schema.Struct({ message: Schema.String }) })

/**
 * Serves the phone's port on this machine's loopback for the scope's lifetime. Each connection is matched with its own
 * USB connection when it is made, so the phone can be unplugged and plugged back in without restarting anything.
 */
export const tunnel = Effect.fn("IPhone.tunnel")(function* (options?: { readonly usbmuxd?: string }) {
  const { createServer } = yield* Effect.promise(() => import("node:net"))
  const run = Effect.runForkWith(yield* Effect.context<never>())
  const clients = new Set<Socket>()
  const server = createServer((client) => {
    clients.add(client)
    client.on("error", () => client.destroy())
    client.on("close", () => clients.delete(client))
    run(
      Usbmux.connect(port, options?.usbmuxd).pipe(
        Effect.match({
          onFailure: (error) => refuse(client, error.message),
          onSuccess: (phone) => join(client, phone),
        }),
      ),
    )
  })
  yield* Effect.addFinalizer(() =>
    Effect.sync(() => {
      server.close()
      for (const client of clients) client.destroy()
    }),
  )
  return yield* Effect.callback<number, Error>((resume) => {
    server.once("error", (error) => resume(Effect.fail(error)))
    server.listen(0, "127.0.0.1", () => resume(Effect.succeed((server.address() as AddressInfo).port)))
  })
})

function join(client: Socket, phone: Socket) {
  if (client.destroyed) return phone.destroy()
  // The app stops generating when its connection closes, so a cancelled request must close it.
  client.on("close", () => phone.destroy())
  phone.on("error", () => client.destroy())
  client.pipe(phone)
  phone.pipe(client)
}

function refuse(client: Socket, message: string) {
  const body = JSON.stringify({ error: { message, type: "iphone_unreachable" } })
  // Keep reading: closing with an unread request would reset the connection before the reply arrives.
  client.resume()
  client.end(
    [
      "HTTP/1.1 503 Service Unavailable",
      "Content-Type: application/json",
      `Content-Length: ${Buffer.byteLength(body)}`,
      "Connection: close",
      "",
      body,
    ].join("\r\n"),
  )
}

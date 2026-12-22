export * as Usbmux from "./usbmux.js"

import { Effect, Schema } from "effect"
import type { Socket } from "node:net"

/**
 * macOS's USB multiplexer, which Xcode also uses: it opens a TCP connection to a port on a plugged-in iPhone and hands
 * the socket over. iOS gives apps no serial port, so this is how an app is reached over the cable.
 */
export const socketPath = "/var/run/usbmuxd"

export class Failed extends Schema.TaggedError<Failed>()("Usbmux.Failed", {
  reason: Schema.Literals(["unavailable", "no-device", "refused", "protocol"]),
  message: Schema.String,
}) {}

const headerSize = 16
const maxReply = 1024 * 1024
const connectionRefused = 3

/** Connects to a TCP port on the first iPhone attached by cable. */
export const connect = Effect.fn("Usbmux.connect")(function* (port: number, path = socketPath) {
  const devices = yield* exchange({ MessageType: "ListDevices" }, path)
  devices.socket.destroy()
  const id = usbDevice(devices.body)
  if (id === undefined)
    return yield* new Failed({
      reason: "no-device",
      message: "No iPhone is connected by USB. Plug it in and unlock it.",
    })
  // usbmuxd reads the port as the integer its big-endian bytes make on a little-endian machine.
  const reply = yield* exchange(
    { MessageType: "Connect", DeviceID: id, PortNumber: ((port & 0xff) << 8) | (port >> 8) },
    path,
  )
  const result = Number(/<key>Number<\/key>\s*<integer>(\d+)<\/integer>/.exec(reply.body)?.[1])
  if (result === 0) return reply.socket
  reply.socket.destroy()
  if (result === connectionRefused)
    return yield* new Failed({
      reason: "refused",
      message: "The iPhone is connected, but the OpenCode app isn't open on it. Open it and keep it on screen.",
    })
  return yield* new Failed({
    reason: "protocol",
    message: `The iPhone refused the USB connection (usbmuxd ${result}).`,
  })
})

/** A phone paired for Wi-Fi sync is listed a second time as a network device, which only answers over Wi-Fi. */
function usbDevice(plist: string) {
  const device = plist
    .split("<key>Properties</key>")
    .slice(1)
    .find((properties) => /<key>ConnectionType<\/key>\s*<string>USB<\/string>/.test(properties))
  const id = device && /<key>DeviceID<\/key>\s*<integer>(\d+)<\/integer>/.exec(device)?.[1]
  return id ? Number(id) : undefined
}

/** Sends one request on a new connection. After a successful Connect, the returned socket is the phone's. */
const exchange = (message: Record<string, string | number>, path: string) =>
  Effect.gen(function* () {
    const { createConnection } = yield* Effect.promise(() => import("node:net"))
    return yield* Effect.callback<{ readonly socket: Socket; readonly body: string }, Failed>((resume) => {
      const socket = createConnection({ path })
      let received = Buffer.alloc(0)
      const fail = () =>
        resume(
          Effect.fail(new Failed({ reason: "unavailable", message: "Can't reach macOS's USB service (usbmuxd)." })),
        )
      const onData = (chunk: Buffer) => {
        received = Buffer.concat([received, chunk])
        if (received.length < headerSize) return
        const size = received.readUInt32LE(0)
        if (size < headerSize || size > maxReply) {
          socket.destroy()
          return resume(Effect.fail(new Failed({ reason: "protocol", message: "usbmuxd sent an unreadable reply." })))
        }
        if (received.length < size) return
        socket.pause()
        socket.off("data", onData)
        socket.off("close", fail)
        if (received.length > size) socket.unshift(received.subarray(size))
        resume(Effect.succeed({ socket, body: received.subarray(headerSize, size).toString("utf8") }))
      }
      // The error listener stays for the socket's life; without one, a later error would be uncaught.
      socket.on("error", fail)
      socket.on("close", fail)
      socket.on("data", onData)
      socket.write(encode(message))
      return Effect.sync(() => socket.destroy())
    })
  }).pipe(
    Effect.timeoutOrElse({
      duration: "5 seconds",
      orElse: () => Effect.fail(new Failed({ reason: "unavailable", message: "macOS's USB service didn't answer." })),
    }),
  )

function encode(message: Record<string, string | number>) {
  const entries = Object.entries({ ClientVersionString: "opencode", ProgName: "opencode", ...message })
    .map(
      ([key, value]) =>
        `<key>${key}</key>${typeof value === "number" ? `<integer>${value}</integer>` : `<string>${value}</string>`}`,
    )
    .join("")
  const body = Buffer.from(`<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>${entries}</dict></plist>`)
  const header = Buffer.alloc(headerSize)
  header.writeUInt32LE(headerSize + body.length, 0)
  header.writeUInt32LE(1, 4) // plist protocol
  header.writeUInt32LE(8, 8) // plist message
  header.writeUInt32LE(1, 12)
  return Buffer.concat([header, body])
}

import { IPhone } from "@opencode/util/iphone"
import { Usbmux } from "@opencode/util/usbmux"
import { describe, expect } from "bun:test"
import { Effect } from "effect"
import { createServer, type Socket } from "node:net"
import path from "node:path"
import { tmpdirScoped } from "./fixture/tmpdir"
import { it } from "./lib/effect"

const device = (id: number, connection: string) =>
  `<dict><key>DeviceID</key><integer>${id}</integer><key>MessageType</key><string>Attached</string><key>Properties</key><dict>
    <key>ConnectionType</key><string>${connection}</string><key>DeviceID</key><integer>${id}</integer></dict></dict>`

/** Speaks usbmuxd's side of the protocol on a Unix socket, answering a Connect with `result` and then as the phone. */
const usbmuxd = Effect.fnUntraced(function* (options: {
  readonly devices: string[]
  readonly result?: number
  readonly phone?: (socket: Socket) => void
}) {
  const file = path.join((yield* tmpdirScoped()).path, "usbmuxd")
  const requests: string[] = []
  const sockets = new Set<Socket>()
  const server = createServer((socket) => {
    sockets.add(socket)
    socket.on("error", () => socket.destroy())
    socket.once("data", (data) => {
      const request = data.subarray(16, data.readUInt32LE(0)).toString()
      requests.push(request)
      const connecting = request.includes("<string>Connect</string>")
      const body = Buffer.from(
        connecting
          ? `<plist><dict><key>Number</key><integer>${options.result ?? 0}</integer></dict></plist>`
          : `<plist><dict><key>DeviceList</key><array>${options.devices.join("")}</array></dict></plist>`,
      )
      const header = Buffer.alloc(16)
      header.writeUInt32LE(16 + body.length, 0)
      // Split the reply: a socket delivers bytes, not messages.
      socket.write(header.subarray(0, 7))
      socket.write(Buffer.concat([header.subarray(7), body]))
      if (connecting && !options.result) options.phone?.(socket)
    })
  })
  yield* Effect.addFinalizer(() =>
    Effect.sync(() => {
      server.close()
      for (const socket of sockets) socket.destroy()
    }),
  )
  yield* Effect.callback<void>((resume) => {
    server.listen(file, () => resume(Effect.void))
  })
  return { file, requests }
})

const status = (port: number) => Effect.promise(() => fetch(`http://127.0.0.1:${port}/status`))

describe("IPhone.tunnel", () => {
  it.live("carries requests to the phone attached by cable, not the one listed over Wi-Fi", () =>
    Effect.gen(function* () {
      const daemon = yield* usbmuxd({
        devices: [device(3, "Network"), device(2, "USB")],
        phone: (socket) =>
          socket.once("data", (data) =>
            socket.end(`HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n${data.toString().split("\r\n")[0]}`),
          ),
      })
      const response = yield* status(yield* IPhone.tunnel({ usbmuxd: daemon.file }))
      expect(yield* Effect.promise(() => response.text())).toBe("GET /status HTTP/1.1")
      expect(daemon.requests[1]).toContain("<key>DeviceID</key><integer>2</integer>")
      // 41434 is 0xA1DA, sent with its bytes swapped.
      expect(daemon.requests[1]).toContain(`<key>PortNumber</key><integer>${0xdaa1}</integer>`)
    }),
  )

  it.live("answers with the reason when the phone can't be reached", () =>
    Effect.gen(function* () {
      const reason = Effect.fnUntraced(function* (file: string) {
        const response = yield* status(yield* IPhone.tunnel({ usbmuxd: file }))
        expect(response.status).toBe(503)
        return ((yield* Effect.promise(() => response.json())) as typeof IPhone.Unreachable.Type).error.message
      })
      expect(yield* reason((yield* usbmuxd({ devices: [device(3, "Network")] })).file)).toContain("Plug it in")
      expect(yield* reason((yield* usbmuxd({ devices: [device(2, "USB")], result: 3 })).file)).toContain(
        "the OpenCode app isn't open",
      )
      expect(yield* reason(path.join((yield* tmpdirScoped()).path, "missing"))).toContain("USB service")
    }),
  )

  it.live("closes the phone's connection when the request is cancelled", () =>
    Effect.gen(function* () {
      const reached = Promise.withResolvers<void>()
      const closed = Promise.withResolvers<void>()
      const daemon = yield* usbmuxd({
        devices: [device(2, "USB")],
        phone: (socket) => {
          socket.on("close", () => closed.resolve())
          socket.once("data", () => reached.resolve())
        },
      })
      const port = yield* IPhone.tunnel({ usbmuxd: daemon.file })
      const abort = new AbortController()
      const request = fetch(`http://127.0.0.1:${port}/v1/chat/completions`, { signal: abort.signal }).catch(
        () => undefined,
      )
      yield* Effect.promise(() => reached.promise)
      abort.abort()
      yield* Effect.promise(() => Promise.all([request, closed.promise]))
    }),
  )
})

describe("Usbmux.connect", () => {
  it.live("reports a connection usbmuxd won't make", () =>
    Effect.gen(function* () {
      const daemon = yield* usbmuxd({ devices: [device(2, "USB")], result: 2 })
      const error = yield* Effect.flip(Usbmux.connect(IPhone.port, daemon.file))
      expect(error.reason).toBe("protocol")
    }),
  )
})

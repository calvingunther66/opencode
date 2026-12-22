import { IPhone } from "@opencode/util/iphone"
import { Effect, Option, Schema } from "effect"
import { EOL } from "node:os"
import { Commands } from "../commands"
import { Runtime } from "../../framework/runtime"

const decodeUnreachable = Schema.decodeUnknownOption(IPhone.Unreachable)

const handler = Effect.fn("cli.iphone")(function* () {
  if (process.platform !== "darwin") return yield* Effect.fail(new Error("opencode iphone needs a Mac."))
  const port = yield* IPhone.tunnel()
  const response = yield* Effect.tryPromise({
    try: async (signal) => {
      const response = await fetch(`http://127.0.0.1:${port}/status`, { signal })
      return { ok: response.ok, body: (await response.json()) as unknown }
    },
    catch: (cause) => new Error("The OpenCode app on the iPhone didn't answer. Reopen it and try again.", { cause }),
  })
  if (!response.ok) {
    const unreachable = decodeUnreachable(response.body)
    return yield* Effect.fail(
      new Error(Option.isSome(unreachable) ? unreachable.value.error.message : "The iPhone app reported an error."),
    )
  }
  const status = yield* Schema.decodeUnknownEffect(IPhone.Status)(response.body).pipe(
    Effect.mapError(() => new Error("The iPhone app and this version of OpenCode don't match. Rebuild the app.")),
  )
  process.stdout.write(format(status) + EOL)
}, Effect.scoped)

export default Runtime.handler(Commands.commands.iphone, () =>
  handler().pipe(
    Effect.catch((error) =>
      Effect.sync(() => {
        process.stderr.write(error.message + EOL)
        process.exitCode = 1
      }),
    ),
  ),
)

export function format(status: IPhone.Status) {
  const rows = [
    ["iPhone", "connected over USB"],
    ["State", status.detail ? `${status.state} (${status.detail})` : status.state],
    ...(status.model ? [["Model", `${status.model.name}, ${Math.floor(status.model.context / 1024)}k context`]] : []),
    ...(status.speed
      ? [["Speed", `${Math.round(status.speed.decode)} tok/s, reads ${Math.round(status.speed.prefill)} tok/s`]]
      : []),
    ["Thermal", status.thermal],
    ...(status.memory === undefined ? [] : [["Memory", `${(status.memory / 1e9).toFixed(1)} GB left for the app`]]),
    ...(status.model && status.state === "ready"
      ? [["Use it", `opencode run -m iphone/${status.model.id} "..."`]]
      : []),
  ]
  return rows.map(([label, value]) => label.padEnd(10) + value).join(EOL)
}

import { Service } from "@opencode/client/effect/service"
import { Colab } from "@opencode/util/colab"
import { Effect, Schedule, Schema } from "effect"
import { EOL } from "node:os"
import { Commands } from "../commands"
import { Runtime } from "../../framework/runtime"
import { ColabRelay } from "../../services/colab-relay"
import { RemoteTunnel } from "../../services/remote-tunnel"
import { ServiceConfig } from "../../services/service-config"

const NOTEBOOK =
  "https://colab.research.google.com/github/calvingunther66/opencode/blob/dev/packages/colab/opencode.ipynb"

const decodeStatus = Schema.decodeUnknownEffect(Colab.Status)

export default Runtime.handler(
  Commands.commands.colab,
  Effect.fn("cli.colab")(function* (input: Runtime.Input<typeof Commands.commands.colab>) {
    if (input.off) {
      yield* ColabRelay.remove()
      process.stdout.write("Forgot the secret. A notebook that uses it can't connect any more." + EOL)
      return
    }
    const existing = input.reset ? undefined : yield* ColabRelay.read()
    if (existing === undefined) yield* ServiceConfig.assertRemoteAllowed()
    yield* RemoteTunnel.ensure()
    const config = existing ?? (yield* ColabRelay.create())
    if ((yield* ServiceConfig.read()).disabled !== true) yield* Service.ensure(yield* ServiceConfig.options())
    if (existing === undefined || input.secret) {
      const hostname = yield* RemoteTunnel.hostname(config.route)
      if (hostname === undefined) return yield* Effect.fail(new Error("The tunnel has no address. Run it again."))
      process.stdout.write(instructions(ColabRelay.secret(`wss://${hostname}`, config.key)) + EOL)
      return
    }
    process.stdout.write(format(yield* status) + EOL)
  }),
)

// A server that just started, or just got its secret, takes a few seconds to open the relay.
const status = Effect.tryPromise(async (signal) => {
  const response = await fetch(`http://127.0.0.1:${Colab.port}/status`, { signal })
  return (await response.json()) as unknown
}).pipe(
  Effect.flatMap(decodeStatus),
  Effect.retry(Schedule.spaced("500 millis")),
  Effect.timeoutOrElse({
    duration: "12 seconds",
    orElse: () =>
      Effect.fail(
        new Error(
          `The relay didn't answer on port ${Colab.port}. Check that OpenCode is running and that no other program uses the port.`,
        ),
      ),
  }),
)

function instructions(secret: string) {
  return [
    "",
    "  1. Open the notebook:",
    `     ${NOTEBOOK}`,
    "  2. Runtime > Change runtime type: pick a GPU, such as A100 or G4 (RTX PRO 6000 Blackwell).",
    "  3. Open Secrets (the key icon on the left), add OPENCODE_SECRET with this value, and allow the notebook to use it:",
    "",
    `     ${secret}`,
    "",
    "  4. Runtime > Run all. The model shows up in OpenCode under Google Colab when it's ready.",
    "",
    "  Keep the secret private: whoever has it can answer as your model, and OpenCode acts on what the model says.",
    "  Colab keeps it for next time. Check on the notebook with `opencode colab`.",
    "",
  ].join(EOL)
}

export function format(status: Colab.Status) {
  const notebook = {
    waiting: "not connected",
    reconnecting: "lost its connection, reconnecting",
    starting: "starting",
    ready: "ready",
    failed: "failed",
  }[status.state]
  const rows = [
    ["Notebook", status.detail ? `${notebook} (${status.detail})` : notebook],
    ["Tunnel", status.url === undefined ? "connecting" : "up"],
    ...(status.gpu ? [["GPU", `${status.gpu.name}, ${Math.round(status.gpu.memory / 2 ** 30)} GB`]] : []),
    ...(status.model ? [["Model", `${status.model.name}, ${Math.floor(status.model.context / 1024)}k context`]] : []),
    ...(status.model && status.state === "ready" ? [["Use it", `opencode run -m colab/${status.model.id} "..."`]] : []),
    ...(status.state === "waiting" ? [["Open it", NOTEBOOK]] : []),
  ]
  return rows.map(([label, value]) => label.padEnd(10) + value).join(EOL)
}

import { define } from "@opencode/plugin/effect/plugin"
import { IPhone } from "@opencode/util/iphone"
import { Effect, Option } from "effect"
import { Environment } from "../../environment/index.js"
import { Flag } from "../../flag.js"
import type { PluginInternal } from "../internal.js"
import { createLocalProviderPlugin } from "./local.js"

export const providerID = "iphone"

/** Room for the summary's instructions, and for the tool results of the step that crosses the limit. */
const SUMMARY_ROOM = 8_000

export const make = createLocalProviderPlugin({
  id: "opencode.provider.iphone",
  providerID,
  name: "iPhone",
  origin: `http://127.0.0.1:${IPhone.port}`,
  discover: (client) =>
    client
      .getJson("/status", IPhone.Status)
      .pipe(Effect.map((status) => (status.model && status.state === "ready" ? [status.model] : []))),
  model: (item) => ({
    id: item.id,
    name: item.name,
    family: item.family,
    tools: true,
    context: item.context,
    output: item.output,
    // The phone holds one conversation. A summary written early would replace it and make the next step read the whole
    // prompt again. A due one continues the conversation, if its instructions and reply still fit in the window.
    compaction: {
      type: "summary",
      buffer: Math.min(item.output + SUMMARY_ROOM, Math.floor(item.context / 4)),
      background: false,
    },
  }),
})

/** Runs models on an iPhone attached by USB, through the app in packages/iphone. */
export const IPhonePlugin = define({
  id: "opencode.provider.iphone",
  effect: Effect.fn(function* (ctx) {
    if (process.platform !== "darwin" || !(yield* Flag.enabled("iphone"))) return
    const environment = yield* Effect.serviceOption(Environment.Service)
    if (Option.isSome(environment) && !environment.value.local) return
    const port = yield* IPhone.tunnel().pipe(
      Effect.catch((cause) =>
        Effect.logWarning("failed to open the iPhone tunnel", { cause }).pipe(Effect.as(undefined)),
      ),
    )
    if (port === undefined) return
    // The phone keeps one conversation's prompt processed. A title request would replace it and make the next step
    // process the whole prompt again, so new sessions are named after their first line instead.
    yield* ctx.session.hook(
      "title",
      (event) =>
        Effect.sync(() => {
          const text = event.messages
            .flatMap((message) => message.content.flatMap((part) => (part.type === "text" ? [part.text] : [])))
            .join("\n")
          if (text.includes("\nCurrent title: ")) return
          event.result = /<message>\n([\s\S]*)\n<\/message>/
            .exec(text)?.[1]
            .split("\n")
            .map((line) => line.trim())
            .find(Boolean)
        }),
      { providerID },
    )
    // Checking costs one small request over the cable, so the model appears soon after the app is opened.
    yield* make(`http://127.0.0.1:${port}`, "5 seconds").effect(ctx)
  }),
} satisfies PluginInternal.InternalPlugin)

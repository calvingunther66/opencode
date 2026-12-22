import { define } from "@opencode/plugin/effect/plugin"
import { Colab } from "@opencode/util/colab"
import { Effect, Option } from "effect"
import { Environment } from "../../environment/index.js"
import { Flag } from "../../flag.js"
import type { PluginInternal } from "../internal.js"
import { createLocalProviderPlugin } from "./local.js"

export const make = createLocalProviderPlugin({
  id: "opencode.provider.colab",
  providerID: "colab",
  name: "Google Colab",
  origin: `http://127.0.0.1:${Colab.port}`,
  discover: (client) =>
    client
      .getJson("/status", Colab.Status)
      .pipe(
        Effect.map((status) =>
          status.model && (status.state === "ready" || status.state === "reconnecting") ? [status.model] : [],
        ),
      ),
  model: (item) => ({
    id: item.id,
    name: item.name,
    family: item.family,
    tools: true,
    context: item.context,
    output: item.output,
  }),
})

/** Runs models on a Google Colab GPU, through the notebook in packages/colab and the CLI's `ColabRelay`. */
export const ColabPlugin = define({
  id: "opencode.provider.colab",
  effect: Effect.fn(function* (ctx) {
    if (!(yield* Flag.enabled("colab"))) return
    const environment = yield* Effect.serviceOption(Environment.Service)
    if (Option.isSome(environment) && !environment.value.local) return
    // Checking costs one loopback request, so the model appears soon after the notebook is ready.
    yield* make(undefined, "5 seconds").effect(ctx)
  }),
} satisfies PluginInternal.InternalPlugin)

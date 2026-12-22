import { Config } from "@opencode/core/config"
import { Model } from "@opencode/core/model"
import { Plugin } from "@opencode/core/plugin"
import { PluginHost } from "@opencode/core/plugin/host"
import { make, providerID } from "@opencode/core/plugin/provider/iphone"
import { Provider } from "@opencode/core/provider"
import { describe, expect } from "bun:test"
import { Effect, Layer } from "effect"
import { testEffect } from "../lib/effect"
import { eventually } from "../lib/eventually"
import { PluginTestLayer } from "./fixture"

const it = testEffect(Layer.merge(PluginTestLayer, Config.testLayer()))

describe("IPhonePlugin", () => {
  for (const [context, output, buffer] of [
    [98_304, 4_096, 12_096],
    [32_000, 4_096, 8_000],
  ]) {
    it.live(`leaves room for a summary in a ${context}-token window`, () =>
      Effect.acquireUseRelease(
        Effect.sync(() =>
          Bun.serve({
            port: 0,
            fetch: () =>
              Response.json({
                state: "ready",
                model: { id: "gemma-4-e4b", name: "Gemma 4 E4B", family: "gemma", context, output },
                thermal: "cool",
              }),
          }),
        ),
        (server) =>
          Effect.gen(function* () {
            const plugin = yield* Plugin.Service
            const models = yield* Model.Service
            yield* make(server.url.origin, "1 hour").effect(yield* PluginHost.make(plugin, "test"))
            const model = yield* eventually(
              models.get(Provider.ID.make(providerID), Model.ID.make("gemma-4-e4b")),
              (item) => item !== undefined,
            )
            expect(model).toMatchObject({
              name: "Gemma 4 E4B",
              capabilities: { tools: true, input: ["text"] },
              limit: { context, output },
              settings: { compaction: { type: "summary", buffer, background: false } },
            })
          }),
        (server) => Effect.promise(() => server.stop(true)),
      ),
    )
  }
})

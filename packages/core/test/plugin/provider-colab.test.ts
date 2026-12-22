import { Config } from "@opencode/core/config"
import { Model } from "@opencode/core/model"
import { Plugin } from "@opencode/core/plugin"
import { PluginHost } from "@opencode/core/plugin/host"
import { make } from "@opencode/core/plugin/provider/colab"
import { Provider } from "@opencode/core/provider"
import { describe, expect } from "bun:test"
import { Effect, Layer } from "effect"
import { testEffect } from "../lib/effect"
import { eventually } from "../lib/eventually"
import { PluginTestLayer } from "./fixture"

const it = testEffect(Layer.merge(PluginTestLayer, Config.testLayer()))

describe("ColabPlugin", () => {
  it.live("lists the notebook's model through a short drop, and drops it when the notebook is gone", () =>
    Effect.acquireUseRelease(
      Effect.sync(() => {
        const notebook = { state: "starting" }
        const server = Bun.serve({
          port: 0,
          fetch: () =>
            Response.json(
              notebook.state === "waiting"
                ? notebook
                : {
                    ...notebook,
                    gpu: { name: "NVIDIA A100-SXM4-80GB", memory: 85_899_345_920 },
                    model: { id: "qwen", name: "Qwen", family: "qwen", context: 262_144, output: 32_768 },
                  },
            ),
        })
        return { notebook, server }
      }),
      ({ notebook, server }) =>
        Effect.gen(function* () {
          const plugin = yield* Plugin.Service
          const models = yield* Model.Service
          const listed = models.get(Provider.ID.make("colab"), Model.ID.make("qwen"))
          yield* make(server.url.origin, "10 millis").effect(yield* PluginHost.make(plugin, "test"))
          expect(yield* listed).toBeUndefined()
          notebook.state = "ready"
          expect(yield* eventually(listed, (item) => item !== undefined)).toMatchObject({
            name: "Qwen",
            capabilities: { tools: true, input: ["text"] },
            limit: { context: 262_144, output: 32_768 },
          })
          notebook.state = "reconnecting"
          yield* Effect.sleep("50 millis")
          expect(yield* listed).toBeDefined()
          notebook.state = "waiting"
          yield* eventually(listed, (item) => item === undefined)
        }),
      ({ server }) => Effect.promise(() => server.stop(true)),
    ),
  )
})

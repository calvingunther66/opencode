export * as Colab from "./colab.js"

import { Schema } from "effect"

/** Where the relay to a Google Colab notebook listens on this machine's loopback. */
export const port = 41435

const Model = Schema.Struct({
  id: Schema.String,
  name: Schema.String,
  family: Schema.String,
  context: Schema.Int,
  output: Schema.Int,
})

const Gpu = Schema.Struct({ name: Schema.String, memory: Schema.Int })

/** What the notebook says about itself. Keep in sync with `packages/colab/opencode.ipynb`. */
export const Notebook = Schema.Struct({
  state: Schema.Literals(["starting", "ready", "failed"]),
  detail: Schema.optional(Schema.String),
  gpu: Schema.optional(Gpu),
  model: Schema.optional(Model),
})
export type Notebook = typeof Notebook.Type

/** `GET /status` from the relay. */
export const Status = Schema.Struct({
  ...Notebook.fields,
  /** `waiting`: no notebook has connected. `reconnecting`: the last one dropped a moment ago and usually comes back. */
  state: Schema.Literals(["waiting", "reconnecting", "starting", "ready", "failed"]),
  /** The relay's public address, once the tunnel is up. */
  url: Schema.optional(Schema.String),
})
export type Status = typeof Status.Type

import type { Model } from "@opencode/schema/model"

const fullCodeModeHidden = ["glob", "grep"] as const
// A phone runs a model of a few billion parameters. Code Mode and the full catalog would cost it context and reading
// time in every conversation, and small models call a few plain tools far more reliably.
const phoneTools = ["edit", "glob", "grep", "read", "shell", "skill", "write"] as const

export interface ModelTools {
  readonly hidden: Set<string>
  readonly direct: Set<string>
  /** Offer these tools alone, all direct and without Code Mode. */
  readonly only?: Set<string>
}

export function modelTools(input: {
  readonly model?: Model.Info
  readonly websearch: boolean
  readonly fullCodeMode: boolean
}): ModelTools {
  const hidden = new Set<string>()
  if (input.model?.providerID === "iphone") return { hidden, direct: new Set(), only: new Set(phoneTools) }
  if (!input.websearch) hidden.add("websearch")
  // Code Mode programs search through shell, so these tools only add noise.
  if (input.fullCodeMode) for (const name of fullCodeModeHidden) hidden.add(name)

  // GPT-5+ edits with patch; every other model edits with edit and write.
  if (input.model) {
    for (const name of usesPatch(input.model) ? ["edit", "write"] : ["patch"]) hidden.add(name)
  }

  return { hidden, direct: new Set<string>() }
}

function usesPatch(model: Model.Info) {
  const id = model.id.toLowerCase()
  const modelID = model.modelID.toLowerCase()
  return (
    (id.includes("gpt-") || modelID.includes("gpt-")) &&
    !id.includes("oss") &&
    !modelID.includes("oss") &&
    !id.includes("gpt-4") &&
    !modelID.includes("gpt-4")
  )
}

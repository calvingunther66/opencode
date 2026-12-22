# OpenCode on Google Colab

Runs the model for OpenCode on a Google Colab GPU, such as an A100 or an RTX PRO 6000 Blackwell. Your computer keeps the
files, tools and sessions; Colab only does the thinking.

```
OpenCode ── 127.0.0.1:41435 ── relay in the OpenCode server ◄── wss, through a tunnel ── notebook ── vLLM on the GPU
```

Colab accepts no incoming connections, so the notebook dials your computer. Nothing on the Colab machine is exposed.

## Set up

1. On your computer, run `opencode colab`. It prints a secret.
2. Open [the notebook](https://colab.research.google.com/github/calvingunther66/opencode/blob/dev/packages/colab/opencode.ipynb)
   and add the secret under **Secrets** as `OPENCODE_SECRET`, with notebook access on. Colab keeps it for next time.
3. Pick a GPU under **Runtime > Change runtime type**, then **Runtime > Run all**.

```sh
opencode colab                              # is the notebook connected, and what is it doing?
opencode run -m colab/qwen3.8-27b-fp8 "..." # or pick Google Colab in the TUI's model list
opencode colab --secret                     # print the secret again
opencode colab --reset                      # replace it
opencode colab --off                        # forget it and stop listening
```

The provider is behind the `colab` flag: on in local builds, and `experimental.colab: true` in a release.

## Models

"auto" takes the first of these that fits. Another one can be picked in the notebook's settings.

| Model             | Weights | GPU memory needed | "auto" on       |
| ----------------- | ------- | ----------------- | --------------- |
| Qwen3.8 27B (FP8) | 31 GB   | 40 GB             | A100, H100, G4  |
| gpt-oss 120B      | 65 GB   | 80 GB             | pick it by hand |
| gpt-oss 20B       | 14 GB   | 24 GB             | L4              |

vLLM takes the longest context that fits, up to what the model allows. For any other Hugging Face model, type its name
and pass its tool-call and reasoning parsers as extra vLLM flags. One model runs at a time.

vLLM is pinned to 0.35.0, whose wheels are built for CUDA 13.0. Colab's driver (580) supports that; newer nightlies are
built for CUDA 13.2. Qwen4 35B-A3B needs vLLM 0.36, so it isn't in the list yet.

## The secret

The secret holds the relay's address and a random key. The address is a tunnel by
[OpenTunnel](https://github.com/anomalyco/opentunnel), whose TLS ends on your computer, so its servers can't read the
traffic. It leads to a listener that only speaks the relay's protocol, never to the OpenCode server.

Keep it private. It gives no access to your computer by itself, but whoever has it can answer as your model, and OpenCode
acts on what the model says, within your permission settings. `opencode colab --reset` replaces it.

The other way round, all your computer can ask of the notebook is a chat completion.

## Limits

- A GPU uses compute units while the runtime is connected, also when idle. The notebook releases it after 30 minutes
  without a request.
- One notebook at a time. A second one with the same secret takes over, and the first stops.
- When the connection drops, the notebook reconnects by itself. OpenCode retries a request that hadn't been answered yet.
- Text only, though Qwen3.8 reads images.
- Colab [restricts](https://research.google.com/colaboratory/faq.html#disallowed-activities) some uses. Without a positive
  compute unit balance it doesn't allow bypassing the notebook, and on every runtime it bars "connecting to remote
  proxies" and web services "not related to interactive compute with Colab". Whether this counts is Google's call.

## Layout

- `opencode.ipynb` is the whole Colab side, in one cell to read. It has no other source: edit it there.
- `packages/cli/src/services/colab-relay.ts` is the relay and its protocol, and
  `packages/cli/src/commands/handlers/colab.ts` is `opencode colab`. The native client runs the same command.
- `packages/util/src/colab.ts` is the status both sides share, and `packages/core/src/plugin/provider/colab.ts` the
  provider.

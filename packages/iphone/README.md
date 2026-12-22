# OpenCode on iPhone

Runs the model for OpenCode on an iPhone attached to a Mac by cable. The Mac keeps the files, tools and sessions; the
iPhone only does the thinking, so a Mac without memory to spare can still use an on-device model.

```
OpenCode (Mac) ── 127.0.0.1 ── usbmuxd ── USB ── 127.0.0.1:41434 (iPhone) ── LiteRT-LM on the GPU
```

iOS gives apps no serial port. macOS's `usbmuxd` can open a TCP connection to a port on the phone over the cable
instead, which is how Xcode talks to it. The app listens on the phone's loopback only, so it can't be reached over Wi-Fi.

## Set up

You need Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an iPhone with Developer Mode on. An iPhone 17 Pro
(12 GB) is what this was designed for.

```sh
cd packages/iphone
export DEVELOPMENT_TEAM=<your team ID>
export OPENCODE_PHONE_BUNDLE_ID=<a bundle ID of yours>
xcodegen && open OpenCodePhone.xcodeproj
```

Run it on the iPhone, download a model in the app, and keep the app on screen. Then, on the Mac:

```sh
opencode iphone                                  # is it connected, and how fast is it?
opencode run -m iphone/gemma-4-e4b "..."         # or pick iPhone in the TUI's model list
```

The provider is behind the `iphone` flag: on in local builds, and `experimental.iphone: true` in a release.

## Models and speed

| Model            | Download | Context | Without MTP, by Google | With MTP, in this app |
| ---------------- | -------- | ------- | ---------------------- | --------------------- |
| Gemma 4 E4B      | 3.5 GB   | 32,000  | 25 tokens/s            | 54 tokens/s           |
| Gemma 4 E2B      | 2.5 GB   | 32,000  | 56 tokens/s            | 80–125 tokens/s       |
| Gemma 4 E4B 96k  | 3.4 GB   | 98,304  | —                      | 54 tokens/s           |
| Gemma 4 E2B 128k | 2.4 GB   | 131,072 | —                      | 102 tokens/s          |

Both columns are an iPhone 17 Pro writing on the GPU. The app's were measured over the cable on short coding prompts.
Once a model has run, the runtime keeps a copy prepared for the GPU, so set aside about five thirds of the download's
size.

Everything slows down as the context fills, and more once the phone is hot:

| Model            | Prompt         | Time to read it | Then writes at |
| ---------------- | -------------- | --------------- | -------------- |
| Gemma 4 E4B 96k  | 42,000 tokens  | 1 min 11 s      | 35 tokens/s    |
| Gemma 4 E4B 96k  | 92,000 tokens  | 4 min 30 s, hot | 16 tokens/s    |
| Gemma 4 E2B 128k | 42,000 tokens  | 22 s            | —              |
| Gemma 4 E2B 128k | 126,000 tokens | 3 min 15 s      | 30 tokens/s    |

A session rarely waits that long, because each step only reads what is new. In a session on E4B 96k that read fourteen
files of 6,000 tokens each, a step took 14 seconds at the start and 35 seconds near the end, and compacting it at 94,000
tokens took a minute and a half, all with the phone hot.

The app turns on multi-token prediction (MTP): a small drafter inside the model file guesses the next tokens and the
model checks them together, with the same output.

The context limit is compiled into each file, and the runtime silently falls back to it when asked for more. Google makes
the 96k and 128k files for browsers, so on the phone they're experimental.

The app's context setting starts on Automatic, which loads the largest size that leaves 0.5 GB of the app's memory free.
On an iPhone 17 Pro, E4B gets 96k with 2.3 GB to spare. Its file allows 128k, but that takes 6.67 GiB of GPU memory and
iOS allows 5.67.

What else keeps it quick:

- **One open conversation.** An agent resends its whole history with every step. The app recognizes a request that
  continues the last one and processes only what is new, also when you type a message while the model works.
- **Few tools.** Sessions on the phone get `read`, `edit`, `write`, `glob`, `grep`, `shell` and `skill`, without Code
  Mode or MCP (`modelTools` in `packages/core/src/tool/model-policy.ts`). This saves context, and small models call them
  more reliably.
- **Thoughts stay.** Gemma expects its thoughts to remain between tool calls, so the app keeps them in the open
  conversation. LiteRT-LM would otherwise take them out after each reply. For that it needs about 8 KB of memory per
  character of tool output, which made iOS close the app at 87,000 tokens.
- **No title request.** It would replace the open conversation, so sessions are named after their first line.
- **Room to compact.** OpenCode summarizes a session before its window is full. For the phone it waits until about 12,000
  tokens are left, or a quarter of a small window. The summary then still fits behind the open conversation, so the phone
  doesn't have to read all of it again. OpenCode never writes one in the background here, which would replace that
  conversation.

## Limits

- iOS stops network and GPU work in the background. If the app leaves the screen, requests fail until it's back.
- iOS caps the memory an app can use, even on a 12 GB iPhone. If it closes the app during loading, the app stays below that
  context from then on and says so.
- Long sessions heat the phone, and iOS then slows the GPU. `opencode iphone` and the app show when that happens.
- Text only. The models read images, but the app doesn't load that part.

## Layout

- `PhoneKit` is the server, the chat protocol and conversation reuse. It has no dependencies; run its tests with
  `swift test` in `PhoneKit`.
- `App` is the SwiftUI app, the model downloads and the LiteRT-LM engine.
- The Mac side is `packages/util/src/usbmux.ts` and `iphone.ts` beside it for the cable, and
  `packages/core/src/plugin/provider/iphone.ts` for the provider.
- `opencode iphone` is `packages/cli/src/commands/handlers/iphone.ts`, and `packages/cli-rs/crates/cli/src/commands/iphone.rs`
  in the native client.

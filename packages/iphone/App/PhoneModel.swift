import Foundation

/// A model the app can download. Files are pinned to a commit and checked against their hash.
struct PhoneModel: Identifiable, Hashable {
  let id: String
  let name: String
  let note: String
  let url: URL
  let bytes: Int64
  let sha256: String
  /// Context sizes to offer, smallest first. The largest is the limit compiled into the file: the runtime silently falls
  /// back to it when asked for more, which would leave OpenCode expecting room that isn't there.
  var contexts = [8192, 16384, 32000]
  /// Whether the runtime may run without the drafter. Files that are known to have one ask for it outright.
  var draftsIfAble = false

  var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

  var file: URL { Self.directory.appending(path: "\(id).litertlm") }

  var isDownloaded: Bool { FileManager.default.fileExists(atPath: file.path) }

  /// What the model takes up once it has run: the runtime keeps a copy prepared for the GPU, over half the file's size.
  var bytesInUse: Int64 { bytes * 5 / 3 }

  static let directory = URL.applicationSupportDirectory.appending(path: "Models")
  static let cache = URL.cachesDirectory.appending(path: "LiteRT")

  /// Deletes the model and everything the runtime cached for it, which it names after the model's file.
  func delete() {
    let cached = (try? FileManager.default.contentsOfDirectory(at: Self.cache, includingPropertiesForKeys: nil)) ?? []
    for item in cached where item.lastPathComponent.hasPrefix(file.lastPathComponent) {
      try? FileManager.default.removeItem(at: item)
    }
    try? FileManager.default.removeItem(at: file)
  }

  static let all = [
    PhoneModel(
      id: "gemma-4-e4b", name: "Gemma 4 E4B", note: "Better code",
      url: URL(
        string:
          "https://huggingface.co/litert-community/gemma-4-E4B-it-litert-lm/resolve/b36a48015f01c40eb6f973fc4dd3b7e67d1f734e/gemma-4-E4B-it.litertlm"
      )!,
      bytes: 3_486_040_064, sha256: "5fe10535721076d52470ace26f54952b1648fbbaf5e56f707e5432a74dc5bd1d"),
    PhoneModel(
      id: "gemma-4-e2b", name: "Gemma 4 E2B", note: "About twice as fast",
      url: URL(
        string:
          "https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/c6a1202a829ddd234650c1adaebfa7215c935c8b/gemma-4-E2B-it.litertlm"
      )!,
      bytes: 2_481_831_936, sha256: "3bbd6af6e175fec302cf1a0ebbbf13a0dd15a446215e20abec980042d9f27415"),
    // Google makes these files for browsers and tests them there, but the iOS runtime includes the same engine.
    PhoneModel(
      id: "gemma-4-e4b-96k", name: "Gemma 4 E4B 96k", note: "Experimental, better code in longer sessions",
      url: URL(
        string:
          "https://huggingface.co/litert-community/gemma-4-E4B-it-litert-lm/resolve/b36a48015f01c40eb6f973fc4dd3b7e67d1f734e/gemma-4-E4B-it-gpu.litertlm"
      )!,
      bytes: 3_357_796_980, sha256: "06ae3ca30bb4d7f98b4a34444cf67d31ce822d71af91de7ad5b3f808d4508e2a",
      // The file goes up to 128k, but that takes 6.67 GiB of GPU memory and an iPhone with 12 GB allows 5.67.
      contexts: [32768, 65536, 98304], draftsIfAble: true),
    PhoneModel(
      id: "gemma-4-e2b-128k", name: "Gemma 4 E2B 128k", note: "Experimental, for long sessions",
      url: URL(
        string:
          "https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/c6a1202a829ddd234650c1adaebfa7215c935c8b/gemma-4-E2B-it-gpu.litertlm"
      )!,
      bytes: 2_386_877_044, sha256: "3128b3d7ac7f261fce24d69fb25f1c6138be9abda54f54d6693c759564121396",
      contexts: [32768, 65536, 131072], draftsIfAble: true),
  ]
}

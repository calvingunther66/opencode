import SwiftUI

struct PhoneView: View {
  @Bindable var phone: Phone
  @State private var confirmsDelete = false

  private var isBusy: Bool {
    switch phone.state {
    case .loading, .downloading: return true
    default: return false
    }
  }

  var body: some View {
    NavigationStack {
      List {
        Section { status }
        Section {
          Picker("Model", selection: $phone.model) {
            ForEach(PhoneModel.all) { model in
              Text(model.name).tag(model)
            }
          }
          Picker("Context", selection: $phone.context) {
            Text("Automatic").tag(Int?.none)
            ForEach(phone.model.contexts, id: \.self) { Text("\($0 / 1024)k tokens").tag(Int?.some($0)) }
          }
          Toggle("Think before answering", isOn: $phone.thinking)
        } footer: {
          Text("\(phone.model.note). Automatic loads the largest context that fits this iPhone's memory.")
        }
        .disabled(isBusy)
        if phone.state == .ready {
          Section {
            // Read again every few seconds: neither value announces its changes.
            TimelineView(.periodic(from: .now, by: 3)) { _ in
              VStack(spacing: 12) {
                if let speed = phone.speed {
                  LabeledContent("Writing", value: "\(Int(speed.decode)) tokens/s")
                  LabeledContent("Reading", value: "\(Int(speed.prefill)) tokens/s")
                }
                LabeledContent("Context", value: "\(phone.window / 1024)k tokens")
                LabeledContent("Temperature", value: phone.thermal)
                LabeledContent("Memory left", value: phone.freeMemory)
              }
            }
          }
        }
        if phone.model.isDownloaded && !isBusy {
          Button("Delete \(phone.model.name)", role: .destructive) { confirmsDelete = true }
            .confirmationDialog(
              "Delete \(phone.model.name)? Using it again means downloading \(phone.model.size).",
              isPresented: $confirmsDelete, titleVisibility: .visible
            ) {
              Button("Delete", role: .destructive) { Task { await phone.deleteModel() } }
            }
        }
      }
      .navigationTitle("OpenCode")
    }
  }

  @ViewBuilder private var status: some View {
    switch phone.state {
    case .empty:
      VStack(alignment: .leading, spacing: 12) {
        Text("Download \(phone.model.name) to get started").font(.headline)
        Button("Download \(phone.model.size)") { phone.startDownload() }
          .buttonStyle(.borderedProminent)
      }
      .padding(.vertical, 4)
    case .downloading(let fraction):
      VStack(alignment: .leading, spacing: 12) {
        Text("Downloading \(phone.model.name)").font(.headline)
        ProgressView(value: fraction) {
          // One percent is 35 MB, long enough on slow Wi-Fi to look stuck without the exact amount.
          Text("\(Int64(fraction * Double(phone.model.bytes)), format: .byteCount(style: .file)) of \(phone.model.size)")
            .monospacedDigit()
        }
        Button("Cancel", role: .cancel) { Task { await phone.cancelDownload() } }
      }
      .padding(.vertical, 4)
    case .loading:
      HStack(spacing: 12) {
        ProgressView()
        Text("Loading \(phone.model.name)").font(.headline)
      }
    case .ready:
      VStack(alignment: .leading, spacing: 6) {
        Label(
          phone.serving ? "Ready" : "Paused",
          systemImage: phone.serving ? "cable.connector" : "cable.connector.slash"
        )
        .font(.headline)
        Text(
          phone.replies == 0
            ? "Connect this iPhone to your Mac by cable and choose iPhone in OpenCode's model list. Keep this app on screen."
            : "\(phone.replies) \(phone.replies == 1 ? "reply" : "replies") since the app opened. Keep this app on screen."
        )
        .font(.subheadline).foregroundStyle(.secondary)
      }
    case .failed(let message):
      VStack(alignment: .leading, spacing: 12) {
        Label("Something went wrong", systemImage: "exclamationmark.triangle").font(.headline)
        Text(message).font(.subheadline).foregroundStyle(.secondary)
        Button("Try again") { phone.model.isDownloaded ? phone.reload() : phone.startDownload() }
      }
      .padding(.vertical, 4)
    }
    if let notice = phone.notice {
      Text(notice).font(.subheadline).foregroundStyle(.secondary)
    }
  }
}

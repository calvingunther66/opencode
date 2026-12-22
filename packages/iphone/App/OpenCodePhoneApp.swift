import SwiftUI

@main
struct OpenCodePhoneApp: App {
  @State private var phone = Phone()
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      PhoneView(phone: phone)
        .preferredColorScheme(.dark)
        .task { await phone.launch() }
        .onChange(of: scenePhase) { _, phase in
          // iOS stops an app's network and GPU work in the background, so the server only runs on screen.
          switch phase {
          case .active: Task { await phone.resume() }
          case .background: Task { await phone.pause() }
          default: break
          }
        }
    }
  }
}

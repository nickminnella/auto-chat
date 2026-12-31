import SwiftUI

@main
struct AutoChatApp: App {
    @State private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if model.user.isEmpty { LoginView() } else { ChatView() }
            }
            .environment(model)
            .tint(Theme.accent)
        }
        .onChange(of: phase, initial: true) { _, now in
            if now == .active { model.startPolling() } else if now == .background { model.enterBackground() }
        }
    }
}

enum Theme {
    static let accent = Color(red: 0.36, green: 0.34, blue: 0.92)
    static let gradient = LinearGradient(colors: [Color(red: 0.42, green: 0.30, blue: 0.95),
                                                  Color(red: 0.10, green: 0.66, blue: 0.82)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
}

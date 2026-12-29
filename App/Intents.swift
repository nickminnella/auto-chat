import AppIntents
import Core

/// "Ask auto-chat" for Siri, the Action button, Back Tap and Shortcuts.
struct AskAutoIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask auto-chat"
    static var description = IntentDescription("Tell auto-chat to do something on this iPhone.")

    @Parameter(title: "Request", requestValueDialog: "What should I do?")
    var task: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = AppModel.shared
        guard !model.apiKey.isEmpty else { return .result(dialog: "Add your API key in auto-chat first.") }
        guard await model.refresh() else { return .result(dialog: "Open auto-chat and start the engine first.") }
        let sent = await EngineClient().run(model.request(for: task))
        let dialog: IntentDialog = sent ? "On it." : "I'm still busy with the last request."
        return .result(dialog: dialog)
    }
}

struct AutoShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskAutoIntent(), phrases: ["Ask \(.applicationName)", "Tell \(.applicationName)"],
                    shortTitle: "Ask auto-chat", systemImageName: "wand.and.stars")
    }
}

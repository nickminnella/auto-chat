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
        // A shortcut can hand over nothing, for one when dictation hears no words: ask, don't send it.
        let request = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { throw $task.needsValueError("What should I do?") }
        // Siri gives up at about 30 seconds, so reaching the Mac and waiting for it share one limit.
        let deadline = Date().addingTimeInterval(20)
        let model = AppModel.shared
        // The shortcut is a way in of its own, so it asks too.
        guard !model.user.isEmpty else { return .result(dialog: "Sign in to auto-chat first.") }
        guard !model.apiKey.isEmpty else { return .result(dialog: "Add your API key in auto-chat first.") }
        guard await model.refresh(quietly: true) else {
            let why: IntentDialog = model.onMac ? "I can't reach your Mac. Check that Tailscale is on."
                                                : "Open auto-chat and start the engine first."
            return .result(dialog: why)
        }
        guard await model.run(request) else {
            let why: IntentDialog = model.onMac ? "Your Mac didn't confirm it. Check auto-chat before asking again."
                                                : "I'm still busy with the last request."
            return .result(dialog: why)
        }
        // The engine on this phone takes over the screen, so get out of its way at once.
        guard model.onMac else { return .result(dialog: "On it.") }
        let said = await model.outcome(until: deadline)
        return .result(dialog: IntentDialog(stringLiteral: said))
    }
}

struct AutoShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskAutoIntent(), phrases: ["Ask \(.applicationName)", "Tell \(.applicationName)"],
                    shortTitle: "Ask auto-chat", systemImageName: "wand.and.stars")
    }
}

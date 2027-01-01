import Core
import SwiftUI

struct ChatView: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    @State private var dictation = Dictation()
    @State private var showSettings = false
    @State private var showChats = false
    @FocusState private var typing: Bool

    private static let ideas = [
        ("moon.fill", "Turn on Dark Mode"),
        ("calendar", "What's on my calendar today?"),
        ("map.fill", "Find coffee near me in Maps"),
        ("timer", "Set a timer for 10 minutes"),
    ]

    var body: some View {
        ZStack(alignment: .leading) {
            conversation
                // A swipe from the left edge brings the chats out.
                .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { drag in
                    if drag.startLocation.x < 30, drag.translation.width > 70 { openChats() }
                })
                .accessibilityHidden(showChats)
            if showChats {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .onTapGesture { showChats = false }
                    .gesture(DragGesture().onEnded { if $0.translation.width < -50 { showChats = false } })
                    .transition(.opacity)
                Sidebar { showChats = false }
                    .frame(width: 300)
                    .transition(.move(edge: .leading))
            }
        }
        .animation(.snappy(duration: 0.25), value: showChats)
    }

    private func openChats() {
        typing = false
        showChats = true
    }

    private var conversation: some View {
        NavigationStack {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if model.lines.isEmpty { welcome }
                        ForEach(model.lines) { LineView(line: $0) }
                        if !model.partial.isEmpty { ReplyCard(text: model.partial) }
                        if model.isWorking { working }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: model.lines.count) { withAnimation { scroller.scrollTo("end") } }
                .onChange(of: model.chats.currentID) { scroller.scrollTo("end") }
                .onChange(of: model.partial) { scroller.scrollTo("end") }
                .onAppear { scroller.scrollTo("end") }
            }
            .background(Color(.systemGroupedBackground))
            .safeAreaInset(edge: .bottom) { inputBar }
            .navigationTitle("auto-chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button("Chats", systemImage: "sidebar.left") { openChats() }
                    EnginePill()
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !model.lines.isEmpty {
                        Button("New chat", systemImage: "square.and.pencil") { model.newChat() }
                            .disabled(model.isWorking)
                    }
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            // From the start too, or a view made after signing out leaves it muted.
            .onChange(of: typing || showSettings, initial: true) { _, busy in model.muted = busy }
            .onChange(of: model.liveMode) { _, live in if live, dictation.listening { dictation.stop() } }
            .alert(model.question?.paused == true ? "Paused" : "Allow this?",
                   isPresented: .constant(model.question != nil), presenting: model.question) { asked in
                Button(asked.paused ? "Stop" : "Don't", role: .cancel) { Task { await model.answer(false, to: asked) } }
                Button(asked.paused ? "Resume" : "Allow") { Task { await model.answer(true, to: asked) } }
            } message: { Text($0.text) }
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 68, height: 68)
                .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            Text(model.onMac ? "What should I do on your Mac's iPhone?" : "What should I do on your iPhone?")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
            VStack(spacing: 8) {
                ForEach(Self.ideas, id: \.1) { icon, idea in
                    Button {
                        Task { await model.send(idea) }
                    } label: {
                        Label(idea, systemImage: icon)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(Color(.secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 24)
    }

    private var working: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text(model.engine != .asking ? "Working…" : model.question?.paused == true ? "Paused" : "Waiting for your OK")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }

    private var inputBar: some View {
        VStack(spacing: 8) {
            if let notice = dictation.problem ?? model.voice.problem ?? model.notice {
                HStack(alignment: .top) {
                    Label(notice, systemImage: "exclamationmark.circle").font(.footnote)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") {
                        model.notice = nil; model.voice.problem = nil; dictation.problem = nil
                    }
                        .labelStyle(.iconOnly).font(.footnote)
                }
                .padding(10)
                .background(.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 12))
            }
            HStack(alignment: .bottom, spacing: 8) {
                if model.liveMode { liveButton } else { talkButton }

                TextField(prompt, text: spoken.map { .constant($0) } ?? $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($typing)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))

                if model.isWorking {
                    round("stop.fill", label: "Stop", color: .red) { Task { await model.stop() } }
                }
                // In live mode a running task can be typed to as well: it is replaced.
                if !draft.isEmpty, model.liveMode || !model.isWorking {
                    round("arrow.up", label: "Send", color: Theme.accent) {
                        let text = draft
                        draft = ""
                        typing = false
                        Task { await model.follow(text) }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// Words being spoken, shown where typing would be.
    private var spoken: String? {
        if dictation.listening { return dictation.text }
        return model.hearing.isEmpty ? nil : model.hearing
    }

    private var prompt: String {
        if dictation.listening { return "Listening…" }
        guard model.voice.running else { return "Ask or tell…" }
        if model.voice.saying != nil { return "Talk to interrupt…" }
        return model.isWorking ? "Say what to change, or “stop”" : "Listening…"
    }

    private var talkButton: some View {
        micButton(dictation.listening ? "waveform" : "mic.fill", active: dictation.listening,
                  label: dictation.listening ? "Stop and send" : "Talk") {
            if dictation.listening {
                let heard = dictation.stop()
                Task { await model.send(heard) }
            } else {
                typing = false
                Task { await dictation.start() }
            }
        }
        .disabled(model.isWorking)
    }

    /// Live mode listens by itself; this pauses it and brings it back.
    private var liveButton: some View {
        micButton(model.voice.running ? "waveform" : "mic.slash.fill", active: model.voice.running,
                  label: model.voice.running ? "Pause listening" : "Listen") {
            typing = false
            model.toggleListening()
        }
    }

    private func micButton(_ symbol: String, active: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .symbolEffect(.variableColor, isActive: active)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(active ? AnyShapeStyle(.red) : AnyShapeStyle(Theme.gradient), in: Circle())
        }
        .accessibilityLabel(label)
    }

    private func round(_ symbol: String, label: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.headline).foregroundStyle(.white)
                .frame(width: 44, height: 44).background(color, in: Circle())
        }
        .accessibilityLabel(label)
    }
}

private struct LineView: View {
    let line: Line

    var body: some View {
        switch line.kind {
        case .user:
            Text(line.text)
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Theme.accent, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .copyMenu(line.text, cornerRadius: 20)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 48).padding(.top, 8)
        case .reply:
            ReplyCard(text: line.text)
        case .action:
            Label(line.text, systemImage: symbol).font(.footnote).foregroundStyle(.secondary)
                .copyMenu(line.text, cornerRadius: 6)
        case .note:
            Text(line.text).font(.footnote).italic().foregroundStyle(.secondary)
                .copyMenu(line.text, cornerRadius: 6)
        case .error:
            Label(line.text, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline).foregroundStyle(.orange)
                .copyMenu(line.text, cornerRadius: 6)
        }
    }

    private var symbol: String {
        let text = line.text
        if text.hasPrefix("Tap") || text.hasPrefix("Hold") { return "hand.tap" }
        if text.hasPrefix("Type") { return "keyboard" }
        if text.hasPrefix("Open") { return "arrow.up.forward.app" }
        if text.hasPrefix("Scroll") { return "arrow.up.and.down" }
        if text.hasPrefix("Drag") || text.hasPrefix("Draw") { return "hand.draw" }
        if text.hasPrefix("Clear") { return "delete.left" }
        if text.hasPrefix("Paste") { return "doc.on.clipboard" }
        if text.hasPrefix("Look") { return "eye" }
        if text.hasPrefix("Back") { return "arrow.uturn.backward" }
        if text.hasPrefix("Go to") { return "house" }
        if text.hasPrefix("Wait") { return "clock" }
        if text.hasPrefix("Couldn't") { return "exclamationmark.circle" }
        return "circle.fill"
    }
}

private struct ReplyCard: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(.title3, design: .rounded))
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .copyMenu(text, cornerRadius: 18)
    }
}

private extension View {
    func copyMenu(_ text: String, cornerRadius: CGFloat) -> some View {
        contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
            }
    }
}

private struct EnginePill: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            Task { await model.startEngine() }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title).font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(color.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(model.engine != .offline)
    }

    private var title: String {
        if model.rearming { return "Re-arming" }
        switch model.engine {
        case .offline: return model.onMac ? "Connect" : "Start"
        case .starting: return "Starting"
        case .ready: return model.onMac ? "Mac ready" : "Ready"
        case .busy, .asking: return "Busy"
        }
    }

    private var color: Color {
        switch model.engine {
        case .offline: return .orange
        case .starting: return .yellow
        case .ready: return .green
        case .busy, .asking: return Theme.accent
        }
    }
}

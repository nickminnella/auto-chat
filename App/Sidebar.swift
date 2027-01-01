import Core
import SwiftUI

/// Earlier chats, slid in from the left.
struct Sidebar: View {
    @Environment(AppModel.self) private var model
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Chats").font(.system(.title2, design: .rounded, weight: .bold))
                Spacer()
                Button("New chat", systemImage: "square.and.pencil") { model.newChat(); close() }
                    .labelStyle(.iconOnly).font(.title3)
                    .disabled(model.isWorking)
                Button("Hide chats", systemImage: "sidebar.left", action: close)
                    .labelStyle(.iconOnly).font(.title3)
                    .padding(.leading, 12)
            }
            .padding(16)

            if model.chats.history.isEmpty {
                Text("Your chats will be listed here.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
                Spacer()
            } else {
                List(model.chats.history) { chat in
                    HStack(spacing: 4) {
                        Button {
                            model.openChat(chat.id)
                            close()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(chat.title).lineLimit(2)
                                Text(chat.updated, format: .relative(presentation: .named))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        // In sight, for anyone who doesn't think to swipe or hold.
                        Menu {
                            delete(chat)
                        } label: {
                            Image(systemName: "ellipsis")
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Options for \(chat.title)")
                    }
                    .listRowBackground(chat.id == model.chats.currentID ? Theme.accent.opacity(0.16) : Color.clear)
                    .swipeActions { delete(chat) }
                    .contextMenu { delete(chat) }
                    // A running task keeps you on its chat.
                    .disabled(model.isWorking)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(Color(.secondarySystemBackground).ignoresSafeArea())
    }

    private func delete(_ chat: Chat) -> some View {
        Button("Delete", systemImage: "trash", role: .destructive) { model.deleteChat(chat.id) }
    }
}

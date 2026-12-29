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
                    .listRowBackground(chat.id == model.chats.currentID ? Theme.accent.opacity(0.16) : Color.clear)
                    .swipeActions {
                        Button("Delete", systemImage: "trash", role: .destructive) { model.deleteChat(chat.id) }
                    }
                    // A running task keeps you on its chat.
                    .disabled(model.isWorking)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(Color(.secondarySystemBackground).ignoresSafeArea())
    }
}

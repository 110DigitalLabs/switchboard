import SwiftUI

struct TerminalPane: View {
    @Environment(SessionStore.self) private var store

    var body: some View {
        if let terminal = store.selectedTerminal {
            HSplitView {
                VStack(spacing: 0) {
                    TerminalHostView(terminal: terminal)
                    if let session = store.sessions.first(where: { $0.id == store.selectedID }) {
                        Divider()
                        SessionStatusBar(session: session)
                    }
                }
                .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
                if let id = store.selectedID, store.isDrawerOpen(id), let drawer = store.selectedDrawer {
                    TerminalDrawer(terminal: drawer) { store.closeDrawer(id) }
                        .frame(minWidth: 280, idealWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        } else {
            ContentUnavailableView {
                Label("No Session Selected", systemImage: "terminal")
            } description: {
                Text("Select a session, or press ⌘N to start one.")
            }
        }
    }
}

/// The session's plain shell, beside the agent. Closing it ends the shell.
private struct TerminalDrawer: View {
    let terminal: SessionTerminal
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Label("Terminal", systemImage: "terminal")
                Spacer(minLength: 4)
                Button(action: close) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Close the terminal and end its shell (⌘J)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(.bar)
            Divider()
            TerminalHostView(terminal: terminal)
        }
    }
}

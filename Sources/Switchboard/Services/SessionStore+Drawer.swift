import AppKit

/// The terminal drawer: a plain shell beside a session, for running a
/// command the agent asked for. It lives only while the drawer is open;
/// closing the drawer, its shell exiting, or closing the row ends it.
extension SessionStore {
    func isDrawerOpen(_ id: UUID) -> Bool { drawerIDs.contains(id) }

    var selectedDrawer: SessionTerminal? {
        guard let id = selectedID, drawerIDs.contains(id) else { return nil }
        return terminals.drawer(for: id)
    }

    /// Cmd-J: open the selected row's drawer, or close it when open.
    func toggleDrawer() {
        guard let id = selectedID else { return }
        if drawerIDs.contains(id) { closeDrawer(id) } else { openDrawer(id) }
    }

    func openDrawer(_ id: UUID, startShell: Bool = true) {
        guard !drawerIDs.contains(id), let session = sessions.first(where: { $0.id == id }) else { return }
        drawerIDs.insert(id)
        guard startShell else { return }
        let terminal = terminals.makeDrawer(for: session)
        terminal.onExit = { [weak self] _ in self?.closeDrawer(id) }
        terminal.start(SessionLaunch(directory: Self.drawerDirectory(for: session), command: nil))
    }

    /// Ends the drawer's shell and hands focus back to the session.
    func closeDrawer(_ id: UUID) {
        guard drawerIDs.remove(id) != nil else { return }
        terminals.removeDrawer(for: id)
        guard id == selectedID else { return }
        DispatchQueue.main.async { [weak self] in
            guard let view = self?.selectedTerminal?.view, let window = view.window else { return }
            window.makeFirstResponder(view)
        }
    }

    /// Where the agent works: its worktree if still there, else the row's
    /// folder, else home.
    nonisolated static func drawerDirectory(
        for session: Session, home: String = NSHomeDirectory(),
        directoryExists: (String) -> Bool = SessionLaunch.directoryExists
    ) -> String {
        [session.workingDirectory, session.folderPath].compactMap { $0 }.first(where: directoryExists) ?? home
    }
}

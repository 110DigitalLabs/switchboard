import Foundation

/// Keeps every session's terminal alive, keyed by session ID, so changing the
/// selection never recreates or kills a shell.
@MainActor
final class TerminalRegistry {
    private var terminals: [UUID: SessionTerminal] = [:]
    /// Each session's optional plain shell in the right-hand drawer.
    private var drawers: [UUID: SessionTerminal] = [:]
    let hooks: HookInstallation?
    private(set) var appearance = TerminalAppearance()
    private(set) var theme = TerminalTheme.system

    init(hooks: HookInstallation?) {
        self.hooks = hooks
    }

    /// Restyles every open terminal and the ones made after.
    func apply(_ appearance: TerminalAppearance, theme: TerminalTheme) {
        self.appearance = appearance
        self.theme = theme
        for terminal in terminals.values { appearance.apply(theme, to: terminal.view) }
        for terminal in drawers.values { appearance.apply(theme, to: terminal.view) }
    }

    func terminal(for id: UUID) -> SessionTerminal? { terminals[id] }

    func makeTerminal(for session: Session) -> SessionTerminal {
        let terminal = SessionTerminal(session: session, hooks: hooks)
        appearance.apply(theme, to: terminal.view)
        terminals[session.id] = terminal
        return terminal
    }

    /// Ending a session's terminal ends its drawer too.
    func remove(_ id: UUID) {
        removeDrawer(for: id)
        guard let terminal = terminals.removeValue(forKey: id) else { return }
        Self.end(terminal)
    }

    /// Quitting: end every shell and agent so none outlives the app.
    func endAll() {
        for terminal in Array(terminals.values) + Array(drawers.values) { terminal.endNow() }
    }

    func drawer(for id: UUID) -> SessionTerminal? { drawers[id] }

    /// A bare login shell, with no hooks and a row ID of its own.
    func makeDrawer(for session: Session) -> SessionTerminal {
        removeDrawer(for: session.id)
        let terminal = SessionTerminal(session: session, hooks: nil, rowID: UUID())
        appearance.apply(theme, to: terminal.view)
        drawers[session.id] = terminal
        return terminal
    }

    func removeDrawer(for id: UUID) {
        guard let terminal = drawers.removeValue(forKey: id) else { return }
        Self.end(terminal)
    }

    private static func end(_ terminal: SessionTerminal) {
        terminal.onExit = nil
        terminal.terminate()
        terminal.view.removeFromSuperview()
    }
}

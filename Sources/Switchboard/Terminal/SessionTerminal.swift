import AppKit
import SwiftTerm

/// One session's terminal view and shell process. Lives as long as the row,
/// independent of whether it is on screen.
@MainActor
final class SessionTerminal: NSObject, LocalProcessTerminalViewDelegate {
    let view: FocusingTerminalView
    var onExit: ((Int32?) -> Void)?

    private let rowID: UUID
    private let extraEnvironment: [String: String]
    private var pendingCommand: String?
    private var pendingDraft: String?
    private var draftAttempts = 0
    /// Whether the agent's SessionStart hook will say when its input is up.
    private let agentReportsStart: Bool

    /// `rowID` defaults to the session's; a drawer shell passes its own so
    /// nothing it runs reports as the session's agent.
    init(session: Session, hooks: HookInstallation?, rowID: UUID? = nil) {
        self.rowID = rowID ?? session.id
        extraEnvironment = hooks?.environment(for: session.agent) ?? [:]
        agentReportsStart = hooks != nil && session.agent.reportsSessionStartReliably
        view = FocusingTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        super.init()
        view.processDelegate = self
    }

    var isRunning: Bool { view.process?.running ?? false }

    /// Starts the login shell in the launch directory, then types the agent's
    /// command into it so it lands in shell history and can be re-run.
    func start(_ launch: SessionLaunch) {
        let base = ProcessInfo.processInfo.environment
        let shell = ShellEnvironment.loginShell(from: base)
        let env = ShellEnvironment.variables(base: base, rowID: rowID, extra: extraEnvironment)
        pendingCommand = launch.command
        pendingDraft = launch.draft
        draftAttempts = 0

        view.setProcessOutputHandler { [weak self] in
            Task { @MainActor in self?.shellProducedOutput() }
        }
        view.startProcess(
            executable: shell,
            args: [],
            environment: ShellEnvironment.pairs(env),
            execName: ShellEnvironment.loginExecName(for: shell),
            currentDirectory: launch.directory
        )
        // SwiftTerm's forkpty leaves the PTY master inheritable, so every
        // later shell would hold every earlier terminal open: closing a row
        // or quitting would then never hang its terminal up, and the agent
        // in it, blocked writing to a full terminal, would outlive the app.
        if let fd = view.process?.childfd { Self.closeOnExec(fd) }
        // Shells with silent startup files print nothing before the prompt.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.typePendingCommand()
        }
    }

    /// Draws with Metal instead of CoreGraphics. The CoreGraphics path
    /// redraws on the main thread, which made typing into agents' full-screen
    /// interfaces lag. SwiftTerm needs the view in a window first; when Metal
    /// is unavailable the view keeps drawing with CoreGraphics.
    func useGPURendering() {
        guard view.window != nil, !view.isUsingMetalRenderer else { return }
        do {
            try view.setUseMetal(true)
        } catch {
            NSLog("Switchboard: Metal rendering unavailable, using CoreGraphics: \(error)")
        }
    }

    /// Hangs up the shell and its foreground job the way closing a terminal
    /// window does, escalating until both are gone (see `ProcessReaper`).
    func terminate() {
        pendingCommand = nil
        pendingDraft = nil
        guard let (shell, group) = runningProcesses else { return }
        ProcessReaper.hangUp(shell: shell, foregroundGroup: group)
    }

    static func closeOnExec(_ fd: Int32) {
        guard fd >= 0 else { return }
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0 else { return }
        _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
    }

    /// For app quit: signals at once, since nothing runs afterwards.
    func endNow() {
        guard let (shell, group) = runningProcesses else { return }
        ProcessReaper.endNow(shell: shell, foregroundGroup: group)
    }

    private var runningProcesses: (shell: pid_t, group: pid_t)? {
        guard isRunning, let process = view.process, process.shellPid > 0 else { return nil }
        let fd = process.childfd
        return (process.shellPid, fd >= 0 ? tcgetpgrp(fd) : -1)
    }

    private func shellProducedOutput() {
        view.setProcessOutputHandler(nil)
        // Give the line editor a moment to take over the TTY after the prompt.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            self?.typePendingCommand()
        }
    }

    private func typePendingCommand() {
        guard let command = pendingCommand, isRunning else { return }
        pendingCommand = nil
        view.send(txt: command + "\r")
        // Agents without reliable hooks never report that they started; for
        // the rest, a timer could type into a startup dialog instead.
        guard pendingDraft != nil, !agentReportsStart else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            self?.typeDraft()
        }
    }

    /// The agent reported its session start: its input box is up, so the
    /// draft prompt can be typed. Return is not pressed.
    func agentDidStart() {
        guard pendingDraft != nil else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            self?.typeDraft()
        }
    }

    /// The only place a draft reaches the PTY. It is typed only while some
    /// process other than the shell (the agent) owns the terminal, so a
    /// draft can never land at a shell prompt, and it is sanitized first.
    private func typeDraft() {
        guard let draft = pendingDraft, pendingCommand == nil, isRunning else { return }
        guard agentIsInForeground else {
            draftAttempts += 1
            guard draftAttempts < Self.maxDraftAttempts else {
                pendingDraft = nil
                NSLog("Switchboard: dropped the draft prompt for row \(rowID): the shell is still in the foreground")
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.typeDraft()
            }
            return
        }
        pendingDraft = nil
        let text = TypedText.sanitize(draft)
        guard !text.isEmpty else { return }
        view.send(txt: text)
    }

    private static let maxDraftAttempts = 5

    /// Whether the PTY's foreground process group is not the shell's own.
    private var agentIsInForeground: Bool {
        guard let process = view.process else { return false }
        let fd = process.childfd
        let shell = process.shellPid
        guard fd >= 0 else { return false }
        return ForegroundProcess.isOtherThanShell(foregroundGroup: tcgetpgrp(fd), shellPID: shell)
    }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        pendingCommand = nil
        pendingDraft = nil
        let status = exitCode.map { "exit code \($0)" } ?? "signal"
        view.feed(text: "\r\n[Shell exited (\(status)). Right-click the session to restart it.]\r\n")
        onExit?(exitCode)
    }

    func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        pendingCommand = nil
        pendingDraft = nil
        onExit?(nil)
    }
}

/// Takes keyboard focus when clicked. With Metal on, clicks land on
/// SwiftTerm's drawing subview, which refuses first responder, so AppKit
/// would leave focus wherever it was (the sidebar's search box, say) and
/// typing would never reach the terminal.
final class FocusingTerminalView: LocalProcessTerminalView {
    override func mouseDown(with event: NSEvent) {
        takeFocus()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        takeFocus()
        super.rightMouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        takeFocus()
        super.otherMouseDown(with: event)
    }

    private func takeFocus() {
        guard let window, window.firstResponder !== self else { return }
        window.makeFirstResponder(self)
    }
}

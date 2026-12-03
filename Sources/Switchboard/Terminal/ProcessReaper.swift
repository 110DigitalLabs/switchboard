import Darwin
import Foundation

/// Ends a terminal's shell and the job in its foreground, such as the agent.
///
/// A hangup to the shell alone is not enough: an agent that ignores or
/// outlasts SIGHUP keeps running, reparented to launchd, so it is no longer
/// a descendant of the app and shows up as running elsewhere (and a relaunch
/// resumes its conversation a second time). So the foreground group gets the
/// hangup too, then SIGTERM, then SIGKILL, for as long as anything is left.
enum ProcessReaper {
    /// Signals now and escalates in the background.
    static func hangUp(shell: pid_t, foregroundGroup: pid_t, grace: Duration = .seconds(3)) {
        let targets = Targets(shell: shell, foregroundGroup: foregroundGroup)
        targets.signal(SIGHUP)
        Task.detached {
            for signal in [SIGTERM, SIGKILL] {
                try? await Task.sleep(for: grace)
                guard targets.anyAlive else { return }
                targets.signal(signal)
            }
        }
    }

    /// For quitting, when nothing will run later: hangup and SIGTERM at once.
    static func endNow(shell: pid_t, foregroundGroup: pid_t) {
        let targets = Targets(shell: shell, foregroundGroup: foregroundGroup)
        targets.signal(SIGHUP)
        targets.signal(SIGTERM)
    }

    /// The shell, and the foreground group when it is not the shell's own.
    /// Both are checked against the shell's session before each signal, so a
    /// reused pid is never hit.
    struct Targets: Sendable {
        let shell: pid_t
        let group: pid_t?

        init(shell: pid_t, foregroundGroup: pid_t) {
            self.shell = shell
            group = ForegroundProcess.isOtherThanShell(foregroundGroup: foregroundGroup, shellPID: shell)
                ? foregroundGroup : nil
        }

        var groupAlive: Bool { group.map { getsid($0) == shell } ?? false }
        var shellAlive: Bool { shell > 0 && getsid(shell) == shell }
        var anyAlive: Bool { groupAlive || shellAlive }

        func signal(_ signal: Int32) {
            if groupAlive, let group { killpg(group, signal) }
            if shellAlive { kill(shell, signal) }
        }
    }
}

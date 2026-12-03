import Darwin
import Foundation
import Testing
@testable import Switchboard

struct ProcessReaperTests {
    /// A shell leading its own session that ignores SIGHUP and SIGTERM, as
    /// an agent that outlives its hangup does.
    private func spawnStubbornSessionLeader() throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        var pid: pid_t = 0
        let argv = ["/bin/sh", "-c", "trap '' HUP TERM; while :; do sleep 1; done"]
        var cArgs = argv.map { strdup($0) } + [nil]
        defer { cArgs.forEach { free($0) } }
        let status = posix_spawn(&pid, "/bin/sh", nil, &attributes, &cArgs, environ)
        try #require(status == 0)
        return pid
    }

    private func exited(_ pid: pid_t, within seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        var status: Int32 = 0
        while Date() < deadline {
            if waitpid(pid, &status, WNOHANG) == pid { return true }
            usleep(50_000)
        }
        return false
    }

    @Test func escalatesUntilAShellIgnoringHangupIsGone() throws {
        let pid = try spawnStubbornSessionLeader()
        usleep(200_000)
        ProcessReaper.hangUp(shell: pid, foregroundGroup: -1, grace: .milliseconds(200))
        #expect(exited(pid, within: 5))
    }

    @Test func pidsOutsideTheShellsSessionAreNeverTargets() {
        // This test process leads no session of that id, so nothing is alive to hit.
        #expect(!ProcessReaper.Targets(shell: 999_999, foregroundGroup: 999_998).anyAlive)
    }

    @Test func foregroundGroupOnlyWhenNotTheShells() {
        #expect(ProcessReaper.Targets(shell: 10, foregroundGroup: 10).group == nil)
        #expect(ProcessReaper.Targets(shell: 10, foregroundGroup: 11).group == 11)
        #expect(ProcessReaper.Targets(shell: 10, foregroundGroup: -1).group == nil)
    }
}

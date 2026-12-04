import Darwin
import Foundation
import Testing
@testable import Switchboard

@MainActor
struct SessionTerminalTests {
    /// A shell must not inherit other terminals' PTY masters, or those
    /// terminals never hang up when their row closes or the app quits.
    @Test func ptyMasterIsNotInheritedByLaterShells() throws {
        let session = Session(kind: .folder, folderPath: NSTemporaryDirectory(), agent: .terminal)
        let terminal = SessionTerminal(session: session, hooks: nil)
        terminal.start(SessionLaunch(directory: NSTemporaryDirectory(), command: nil))
        defer { terminal.terminate() }
        let fd = try #require(terminal.view.process?.childfd)
        #expect(fd >= 0)
        #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
    }
}

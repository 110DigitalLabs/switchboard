import Foundation
import Testing
@testable import Switchboard

struct AppSupportTests {
    /// Tests run in a Debug build, which must keep clear of the installed
    /// app's sessions, hook socket and helper.
    @Test func debugBuildsUseTheirOwnFolder() throws {
        #if DEBUG
        #expect(AppSupport.folderName == "Switchboard Debug")
        #expect(try AppSupport.directory().lastPathComponent == "Switchboard Debug")
        #expect(try SessionFile.standard().url.deletingLastPathComponent().lastPathComponent == "Switchboard Debug")
        #expect(try HealthLog.standardDirectory().deletingLastPathComponent().lastPathComponent == "Switchboard Debug")
        #else
        #expect(AppSupport.folderName == "Switchboard")
        #endif
    }
}

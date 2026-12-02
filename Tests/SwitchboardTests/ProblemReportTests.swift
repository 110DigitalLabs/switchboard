import Foundation
import Testing
@testable import Switchboard

struct ProblemReportTests {
    private let root: URL
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProblemReportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("health"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("reports"), withIntermediateDirectories: true)
    }

    private var environment: ProblemReport.Environment {
        ProblemReport.Environment(healthDirectory: root.appendingPathComponent("health"),
                                  crashReportsDirectory: root.appendingPathComponent("reports"),
                                  version: "0.1.5 (6)", system: "Version 27.0", model: "Mac15,6", now: now)
    }

    private func write(_ text: String, to path: String, age days: Double = 0) throws {
        let url = root.appendingPathComponent(path)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)],
                                              ofItemAtPath: url.path)
    }

    private static let crashText = """
    {"app_name":"Switchboard","bundleID":"dev.switchboard.Switchboard"}
    {"crashReporterKey" : "ABC-123", "procPath" : "/Users/jane/Applications/Switchboard.app",
     "exception" : {"type" : "EXC_BAD_ACCESS", "signal" : "SIGSEGV"},
     "usedImages" : [{"name" : "Switchboard"}, {"name" : "libswiftCore.dylib"}],
     "threads" : [{"frames" : [{"imageIndex" : 1, "symbol" : "idle"}]},
                  {"triggered" : true, "frames" : [{"imageIndex" : 1, "symbol" : "swift_retain"},
                                                   {"imageIndex" : 0, "symbol" : "SessionStore.restore()"}]}]}
    """

    @Test func redactionRemovesTheUsernameAndCrashReporterKey() {
        let text = #"path "/Users/jane/Projects/app" and /Users/jane, key "crashReporterKey" : "ABC-123""#
        let redacted = ProblemReport.redact(text)
        #expect(!redacted.contains("jane"))
        #expect(!redacted.contains("ABC-123"))
        #expect(redacted.contains("/Users/<user>/Projects/app"))
    }

    @Test func crashSummaryNamesTheExceptionAndFirstSwitchboardFrame() {
        let crash = ProblemReport.crash(from: Self.crashText, file: URL(fileURLWithPath: "/x.ips"), date: now)
        #expect(crash.exception == "EXC_BAD_ACCESS SIGSEGV")
        #expect(crash.frame == "SessionStore.restore()")
    }

    @Test func gathersOnlyRecentSwitchboardFiles() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let event = #"{"kind":"hang","ms":2500,"span":"restore","time":"2027-01-15T08:00:00Z","version":"0.1.5 (6)"}"#
        try write(event + "\n", to: "health/events-new.jsonl", age: 1)
        try write(event + "\n", to: "health/events-old.jsonl", age: 30)
        try write("{}", to: "health/metrickit-diagnostics-a.json", age: 2)
        try write("{}", to: "health/metrickit-metrics-a.json", age: 2)
        try write(Self.crashText, to: "reports/Switchboard-2027-01-15.ips", age: 1)
        try write(Self.crashText, to: "reports/Switchboard-2026-11-01.ips", age: 40)
        try write("{}\n{}", to: "reports/calaccessd-2027.ips", age: 1)

        let report = ProblemReport.gather(environment)

        #expect(report.eventFiles.map(\.lastPathComponent) == ["events-new.jsonl"])
        #expect(report.diagnostics.map(\.lastPathComponent) == ["metrickit-diagnostics-a.json"])
        #expect(report.crashes.map(\.file.lastPathComponent) == ["Switchboard-2027-01-15.ips"])
        #expect(report.events.count == 1)

        let summary = report.summary(description: "It froze at /Users/jane/work")
        #expect(summary.contains("1 hang(s), worst 2.5 s during `restore`"))
        #expect(summary.contains("EXC_BAD_ACCESS SIGSEGV at `SessionStore.restore()`"))
        #expect(summary.contains(ProblemReport.marker))
        #expect(!summary.contains("jane"))
    }

    @Test func issueURLCarriesTitleAndStaysShort() {
        let report = ProblemReport(environment: environment, eventFiles: [], crashes: [], diagnostics: [], events: [])
        let url = report.issueURL(description: "Sidebar froze\n" + String(repeating: "x", count: 20_000),
                                  bundleName: "Switchboard-report.zip")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "title" }?.value == "Sidebar froze")
        let body = items.first { $0.name == "body" }?.value ?? ""
        #expect(body.count <= ProblemReport.maxIssueBody + 100)
        #expect(body.hasPrefix("_Drag **Switchboard-report.zip**"))
        #expect(body.hasSuffix(ProblemReport.marker))
    }

    @Test func bundleIsARedactedZip() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try write(Self.crashText, to: "reports/Switchboard-2027-01-15.ips", age: 1)
        let report = ProblemReport.gather(environment)
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let zip = try report.writeBundle(description: "crashed", includeCrashes: true, to: out)

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, out.appendingPathComponent("x").path]
        try unzip.run()
        unzip.waitUntilExit()
        let folder = out.appendingPathComponent("x/\(zip.deletingPathExtension().lastPathComponent)")
        let crash = try String(contentsOf: folder.appendingPathComponent("Switchboard-2027-01-15.ips"), encoding: .utf8)
        #expect(!crash.contains("jane") && !crash.contains("ABC-123"))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("README.md").path))

        let without = try report.writeBundle(description: "", includeCrashes: false, to: root.appendingPathComponent("out2", isDirectory: true).creatingDirectory())
        #expect(without.pathExtension == "zip")
    }
}

private extension URL {
    func creatingDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
        return self
    }
}

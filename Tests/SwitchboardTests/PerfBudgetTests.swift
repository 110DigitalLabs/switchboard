import Foundation
import Testing
@testable import Switchboard

/// Hot paths with a time budget, run on realistic sizes. Each prints
/// `PERF <name> median=<ms>` so the scheduled health check can compare runs.
/// Budgets are several times the measured median on an M-series Mac in a
/// Debug build, so they catch an order-of-magnitude regression without
/// flaking; tighten one only alongside a fix that earns it.
@Suite(.serialized)
struct PerfBudgetTests {
    /// Median milliseconds of `runs` calls after one warm-up.
    private func median(_ name: String, runs: Int = 7, _ body: () throws -> Void) rethrows -> Double {
        try body()
        var samples: [Double] = []
        for _ in 0..<runs {
            let start = SuspendingClock.now
            try body()
            samples.append(Perf.milliseconds(start.duration(to: .now)))
        }
        let ms = samples.sorted()[runs / 2]
        print("PERF \(name) median=\(String(format: "%.2f", ms))")
        return ms
    }

    private static func sessions(_ count: Int) -> [Session] {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        return (0..<count).map { i in
            var s = Session(kind: i % 3 == 0 ? .worktree : .folder, folderPath: "/w/repo-\(i % 40)",
                            agent: .claudeCode, createdAt: base.addingTimeInterval(Double(i)))
            s.ticketID = i % 2 == 0 ? "XYZ-\(i)" : nil
            s.linearProjectName = i % 5 == 0 ? "Project \(i % 4)" : nil
            s.prURLs = i % 4 == 0 ? ["https://github.com/o/r/pull/\(i)"] : []
            s.agentTitle = "Session title number \(i) with a little text"
            s.workingDirectory = "/w/repo-\(i % 40)/.worktrees/branch-\(i)"
            return s
        }
    }

    @Test func persistedStateRoundTripOf500Rows() throws {
        let state = PersistedState(sessions: Self.sessions(500))
        let ms = try median("persistRoundTrip500") {
            _ = try PersistedState.decode(state.encoded())
        }
        #expect(ms < 60)
    }

    @Test func sidebarLayoutOf500Rows() {
        let sessions = Self.sessions(500)
        let ms = median("sidebarLayout500") {
            for grouping in SessionGrouping.allCases {
                _ = SessionOrdering.layout(sessions: sessions, sort: .ticket, grouping: grouping)
            }
        }
        #expect(ms < 150)
    }

    @Test func repoScanOf400Folders() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("PerfBudgetTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        for i in 0..<20 {
            for j in 0..<20 {
                let path = j % 2 == 0 ? "group-\(i)/repo-\(j)/.git" : "group-\(i)/plain-\(j)/src"
                try FileManager.default.createDirectory(at: home.appendingPathComponent(path),
                                                        withIntermediateDirectories: true)
            }
        }
        let ms = median("repoScan400") {
            #expect(RepoScanner.scan(home: home).count == 200)
        }
        #expect(ms < 100)
    }

    @Test func healthLogRecordsOneThousandEvents() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PerfBudgetTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = HealthLog(version: "test")
        log.enable(directory: directory)
        let ms = median("healthLog1000", runs: 3) {
            for i in 0..<1000 { log.record(.span, name: "x", ms: Double(i)) }
            log.flush()
        }
        #expect(ms < 1000)
    }
}

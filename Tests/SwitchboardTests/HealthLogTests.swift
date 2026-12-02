import Foundation
import Testing
@testable import Switchboard

struct HealthLogTests {
    private let directory: URL

    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthLogTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func events(on date: Date) throws -> [HealthLog.Event] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try Data(contentsOf: directory.appendingPathComponent(HealthLog.fileName(for: date)))
        return try data.split(separator: 0x0A).map { try decoder.decode(HealthLog.Event.self, from: Data($0)) }
    }

    @Test func writesNothingUntilEnabled() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = HealthLog(version: "1.0 (1)")
        log.record(.span, name: "restore", ms: 12)
        log.flush()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func appendsOneLinePerEventToTheDaysFile() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = HealthLog(version: "1.0 (1)")
        log.enable(directory: directory)
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        log.record(.span, name: "restore", ms: 12, at: time)
        log.record(.hang, ms: 900, span: "repoScan", active: true, at: time)
        log.record(.memory, mb: 210, at: time)
        log.flush()

        let lines = try events(on: time)
        #expect(lines.map(\.kind) == [.span, .hang, .memory])
        #expect(lines[0] == HealthLog.Event(time: time, version: "1.0 (1)", kind: .span, name: "restore", ms: 12))
        #expect(lines[1].span == "repoScan" && lines[1].active == true)
        #expect(lines[2].mb == 210)
    }

    @Test func enablingPrunesFilesPastRetention() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = directory.appendingPathComponent("events-old.jsonl")
        let recent = directory.appendingPathComponent("events-recent.jsonl")
        try Data().write(to: old)
        try Data().write(to: recent)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-HealthLog.retention - 60)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: recent.path)

        HealthLog(version: "x").enable(directory: directory, now: now)

        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: recent.path))
    }

    @Test func spanEndRecordsItsLength() {
        let span = Perf.begin("test")
        #expect(span.end() >= 0)
        #expect(Perf.currentMainSpan != "test")
    }
}

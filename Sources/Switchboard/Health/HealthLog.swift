import Foundation

/// What the app records about its own health for the scheduled check in
/// `scripts/health`: one JSON object per line, one file per day, in
/// `~/Library/Application Support/Switchboard/Health/`. Off until `enable`,
/// so unit tests and previews write nothing.
final class HealthLog: @unchecked Sendable {
    static let shared = HealthLog()

    struct Event: Codable, Equatable {
        enum Kind: String, Codable {
            /// A timed operation (`Perf.begin`), `ms` long.
            case span
            /// The main thread answered after `ms`. `span` is what it was
            /// running when the hang was noticed; `active` whether the app
            /// was frontmost when it recovered; `stack` the main thread's
            /// frames at that moment (`ThreadStack.describe`) and `uuid` the
            /// executable they belong to.
            case hang
            /// The main thread has not answered for `ms` and may never: if no
            /// `hang` follows, the app was force-quit while stuck.
            case hangOngoing
            /// Physical footprint, `mb`.
            case memory
        }

        var time: Date
        var version: String
        var kind: Kind
        var name: String?
        var ms: Double?
        var mb: Double?
        var span: String?
        var active: Bool?
        var stack: [String]?
        var uuid: String?
    }

    static let retention: TimeInterval = 30 * 24 * 60 * 60

    private let queue = DispatchQueue(label: "dev.switchboard.health-log", qos: .utility)
    private var directory: URL?
    private let version: String
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    init(version: String = HealthLog.bundleVersion) {
        self.version = version
    }

    static var bundleVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    static func standardDirectory() throws -> URL {
        try AppSupport.directory().appendingPathComponent("Health", isDirectory: true)
    }

    var isEnabled: Bool { queue.sync { directory != nil } }

    /// Starts writing to `directory` and deletes files there past `retention`.
    func enable(directory: URL, now: Date = Date()) {
        queue.sync {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            self.directory = directory
            Self.prune(directory, now: now)
        }
    }

    func record(_ kind: Event.Kind, name: String? = nil, ms: Double? = nil, mb: Double? = nil,
                span: String? = nil, active: Bool? = nil, stack: [String]? = nil, uuid: String? = nil,
                at time: Date = Date()) {
        let event = Event(time: time, version: version, kind: kind, name: name, ms: ms, mb: mb,
                          span: span, active: active, stack: stack, uuid: uuid)
        queue.async { [self] in
            guard let directory, var line = try? encoder.encode(event) else { return }
            line.append(0x0A)
            let url = directory.appendingPathComponent(Self.fileName(for: time))
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url)
            }
        }
    }

    /// Waits for queued writes; for tests.
    func flush() { queue.sync {} }

    static func fileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return "events-\(formatter.string(from: date)).jsonl"
    }

    private static func prune(_ directory: URL, now: Date) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys) else { return }
        for file in files {
            let modified = (try? file.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? now
            if now.timeIntervalSince(modified) > retention {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}

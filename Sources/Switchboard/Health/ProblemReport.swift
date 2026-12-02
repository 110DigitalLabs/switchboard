import Foundation

/// What Help ▸ Report a Problem… offers to share: the recent health log,
/// Switchboard's crash reports and MetricKit diagnostics, with the person's
/// username taken out. Nothing is sent from here: the person reads the summary,
/// attaches the bundle to a GitHub issue themselves, or keeps it.
struct ProblemReport {
    static let issuesURL = URL(string: "https://github.com/110DigitalLabs/switchboard/issues/new")!
    /// Lets the scheduled health check find these issues.
    static let marker = "<!-- switchboard-diagnostics v1 -->"
    static let eventDays = 7
    static let reportDays = 14
    /// GitHub refuses very long new-issue URLs; the bundle carries the rest.
    static let maxIssueBody = 6000

    struct Environment {
        var healthDirectory: URL
        var crashReportsDirectory: URL
        var version: String
        var system: String
        var model: String
        var now: Date

        static func current() -> Environment {
            let home = FileManager.default.homeDirectoryForCurrentUser
            return Environment(
                healthDirectory: (try? HealthLog.standardDirectory())
                    ?? home.appendingPathComponent("Library/Application Support/\(AppSupport.folderName)/Health"),
                crashReportsDirectory: home.appendingPathComponent("Library/Logs/DiagnosticReports"),
                version: HealthLog.bundleVersion,
                system: ProcessInfo.processInfo.operatingSystemVersionString,
                model: Self.hardwareModel(),
                now: Date())
        }

        private static func hardwareModel() -> String {
            var size = 0
            sysctlbyname("hw.model", nil, &size, nil, 0)
            var bytes = [CChar](repeating: 0, count: max(size, 1))
            sysctlbyname("hw.model", &bytes, &size, nil, 0)
            return String(cString: bytes)
        }
    }

    struct Crash: Equatable {
        var file: URL
        var date: Date
        var exception: String
        var frame: String
    }

    var environment: Environment
    var eventFiles: [URL]
    var crashes: [Crash]
    var diagnostics: [URL]
    var events: [HealthLog.Event]

    // MARK: Gathering

    static func gather(_ environment: Environment = .current()) -> ProblemReport {
        let fm = FileManager.default
        func files(in directory: URL, within days: Int, matching: (String) -> Bool) -> [URL] {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
            let cutoff = environment.now.addingTimeInterval(-Double(days) * 86_400)
            let urls = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
            return urls.filter { url in
                guard matching(url.lastPathComponent),
                      let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true
                else { return false }
                return (values.contentModificationDate ?? .distantPast) >= cutoff
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        let eventFiles = files(in: environment.healthDirectory, within: eventDays) {
            $0.hasPrefix("events-") && $0.hasSuffix(".jsonl")
        }
        let crashFiles = files(in: environment.crashReportsDirectory, within: reportDays) {
            $0.hasPrefix("Switchboard") && ($0.hasSuffix(".ips") || $0.hasSuffix(".crash") || $0.hasSuffix(".hang"))
        }
        let diagnostics = files(in: environment.healthDirectory, within: reportDays) {
            $0.hasPrefix("metrickit-diagnostics-")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = eventFiles.flatMap { url -> [HealthLog.Event] in
            guard let data = try? Data(contentsOf: url) else { return [] }
            return data.split(separator: 0x0A).compactMap { try? decoder.decode(HealthLog.Event.self, from: Data($0)) }
        }
        let crashes = crashFiles.map { url in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return crash(from: (try? String(contentsOf: url, encoding: .utf8)) ?? "", file: url, date: date ?? environment.now)
        }
        return ProblemReport(environment: environment, eventFiles: eventFiles, crashes: crashes,
                             diagnostics: diagnostics, events: events)
    }

    /// The exception and the first Switchboard frame of the crashed thread
    /// from a macOS `.ips` report: a JSON header line, then a JSON body.
    static func crash(from text: String, file: URL, date: Date) -> Crash {
        var exception = file.pathExtension, frame = "?"
        let body = text.split(separator: "\n", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        if let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] {
            let info = json["exception"] as? [String: Any]
            exception = [info?["type"] as? String, info?["signal"] as? String].compactMap { $0 }.joined(separator: " ")
            let images = (json["usedImages"] as? [[String: Any]])?.map { $0["name"] as? String ?? "?" } ?? []
            let threads = json["threads"] as? [[String: Any]] ?? []
            let crashed = threads.first { $0["triggered"] as? Bool == true } ?? threads.first ?? [:]
            let frames = crashed["frames"] as? [[String: Any]] ?? []
            let symbols: [(image: String, symbol: String)] = frames.compactMap { frame in
                guard let symbol = frame["symbol"] as? String else { return nil }
                let index = frame["imageIndex"] as? Int ?? -1
                return (images.indices.contains(index) ? images[index] : "?", symbol)
            }
            frame = (symbols.first { $0.image == "Switchboard" } ?? symbols.first).map(\.symbol) ?? "?"
        }
        return Crash(file: file, date: date, exception: exception.isEmpty ? "?" : exception, frame: frame)
    }

    // MARK: Redaction

    /// Takes the person out of shared text: home-folder paths become
    /// `/Users/<user>`, and the crash reporter's per-Mac key is dropped.
    static func redact(_ text: String) -> String {
        var text = text.replacingOccurrences(of: #"/Users/[^/\s"'\\]+"#, with: "/Users/<user>",
                                             options: .regularExpression)
        text = text.replacingOccurrences(of: #""crashReporterKey"\s*:\s*"[^"]*""#,
                                         with: #""crashReporterKey" : "<removed>""#, options: .regularExpression)
        return text
    }

    // MARK: Summary

    /// Markdown for the issue body; also the bundle's README.
    func summary(description: String) -> String {
        var lines: [String] = []
        let said = description.trimmingCharacters(in: .whitespacesAndNewlines)
        lines += ["### What happened", "", said.isEmpty ? "_(not described)_" : said, ""]
        lines += ["### Environment", "",
                  "- Switchboard \(environment.version)",
                  "- \(environment.system)",
                  "- \(environment.model)", ""]

        let hangs = events.filter { $0.kind == .hang }
        let stuck = events.filter { $0.kind == .hangOngoing }
        lines += ["### Last \(Self.eventDays) days", ""]
        if hangs.isEmpty && stuck.isEmpty {
            lines.append("- No hangs recorded.")
        } else {
            let worst = hangs.max { ($0.ms ?? 0) < ($1.ms ?? 0) }
            lines.append("- \(hangs.count) hang(s)" + (worst.map {
                String(format: ", worst %.1f s during `%@`", ($0.ms ?? 0) / 1000, $0.span ?? "unknown")
            } ?? ""))
            if !stuck.isEmpty { lines.append("- \(stuck.count) hang(s) still going after 5 s") }
        }
        if let peak = events.compactMap(\.mb).max() {
            lines.append(String(format: "- Memory peak %.0f MB", peak))
        }
        let spans = Dictionary(grouping: events.filter { $0.kind == .span }, by: { $0.name ?? "?" })
        if !spans.isEmpty {
            lines += ["", "| operation | runs | median ms | slowest ms |", "|---|---|---|---|"]
            for name in spans.keys.sorted() {
                let ms = spans[name]!.compactMap(\.ms).sorted()
                guard let slowest = ms.last else { continue }
                lines.append(String(format: "| %@ | %d | %.0f | %.0f |", name, ms.count, ms[ms.count / 2], slowest))
            }
        }
        lines.append("")
        if !crashes.isEmpty {
            lines += ["### Crashes (last \(Self.reportDays) days)", ""]
            let formatter = ISO8601DateFormatter()
            for crash in crashes {
                lines.append("- \(formatter.string(from: crash.date)): \(crash.exception) at `\(crash.frame)`")
            }
            lines.append("")
        }
        lines.append(Self.marker)
        return Self.redact(lines.joined(separator: "\n"))
    }

    func issueURL(description: String, bundleName: String?) -> URL {
        let firstLine = description.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let title = firstLine.isEmpty ? "Problem report" : String(firstLine.prefix(80))
        var body = summary(description: description)
        if let bundleName {
            body = "_Drag **\(bundleName)** from the Finder window that just opened into this box._\n\n" + body
        }
        if body.count > Self.maxIssueBody {
            body = String(body.prefix(Self.maxIssueBody - 40)) + "\n\n…(cut; the bundle has it all)\n" + Self.marker
        }
        var components = URLComponents(url: Self.issuesURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "body", value: body)]
        return components.url!
    }

    // MARK: Bundle

    /// Writes a redacted copy of every included file plus the summary as
    /// README.md into a folder under `directory`, zips it, and returns the zip.
    func writeBundle(description: String, includeCrashes: Bool, to directory: URL) throws -> URL {
        let fm = FileManager.default
        let stamp = ISO8601DateFormatter().string(from: environment.now).replacingOccurrences(of: ":", with: "")
        let name = "Switchboard-report-\(stamp)"
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(summary(description: description).utf8).write(to: folder.appendingPathComponent("README.md"))
        let sources = eventFiles + diagnostics + (includeCrashes ? crashes.map(\.file) : [])
        for source in sources {
            guard let text = try? String(contentsOf: source, encoding: .utf8) else { continue }
            try Data(Self.redact(text).utf8).write(to: folder.appendingPathComponent(source.lastPathComponent))
        }
        let zip = directory.appendingPathComponent("\(name).zip")
        try? fm.removeItem(at: zip)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--keepParent", folder.path, zip.path]
        try ditto.run()
        ditto.waitUntilExit()
        try? fm.removeItem(at: folder)
        guard ditto.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: zip.path])
        }
        return zip
    }
}

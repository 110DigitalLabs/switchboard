import AppKit
import MetricKit

/// Turns on self-measurement for the running app: `HealthLog`, a main-thread
/// hang watchdog, a memory sample every ten minutes, and MetricKit payloads
/// saved beside the log. `scripts/health/collect.py` reads all of it.
final class HealthMonitor: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    /// The main thread blocked this long counts as a hang. Apple's threshold
    /// is 250 ms; below 500 ms it is mostly noise from window resizes.
    static let hangThreshold: Duration = .milliseconds(500)
    static let memoryInterval: TimeInterval = 10 * 60

    static var isEnabledForThisBuild: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["SWITCHBOARD_HEALTH_LOG"] == "1"
        #else
        true
        #endif
    }

    private let directory: URL
    private let log: HealthLog
    private var reportedLaunch = false

    init(directory: URL, log: HealthLog = .shared) {
        self.directory = directory
        self.log = log
    }

    func start() {
        log.enable(directory: directory)
        MXMetricManager.shared.add(self)
        let thread = Thread { [self] in watch() }
        thread.name = "Switchboard hang watchdog"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Called when the main window is on screen; only the first counts.
    @MainActor func windowAppeared() {
        guard !reportedLaunch else { return }
        reportedLaunch = true
        if let ms = Perf.sinceProcessStart() { log.record(.span, name: "launchToWindow", ms: ms) }
    }

    // MARK: Watchdog

    private func watch() {
        // The first sample waits a full interval: at launch the footprint is
        // tiny and would make any later sample look like a leak.
        var lastMemory = Date()
        let main = DispatchQueue.main.sync { ThreadStack.currentThread() }
        while true {
            let sent = SuspendingClock.now
            let answered = DispatchSemaphore(value: 0)
            let state = OSAllocatedUnfairLock<Bool>(initialState: false)
            DispatchQueue.main.async {
                let active = MainActor.assumeIsolated { NSApp?.isActive ?? false }
                state.withLock { $0 = active }
                answered.signal()
            }
            if answered.wait(timeout: .now() + .milliseconds(500)) == .timedOut {
                let span = Perf.currentMainSpan
                // Taken while it is still stuck: by the time it answers, the
                // culprit is gone from the stack.
                let stack = ThreadStack.describe(ThreadStack.capture(main))
                let uuid = ThreadStack.executableUUID
                // Five seconds in, write it down in case it never ends.
                if answered.wait(timeout: .now() + .milliseconds(4500)) == .timedOut {
                    let stuck = ThreadStack.describe(ThreadStack.capture(main))
                    log.record(.hangOngoing, ms: Perf.milliseconds(sent.duration(to: .now)), span: span,
                               stack: stuck, uuid: uuid)
                    answered.wait()
                }
                let blocked = sent.duration(to: .now)
                if blocked >= Self.hangThreshold {
                    log.record(.hang, ms: Perf.milliseconds(blocked), span: span,
                               active: state.withLock { $0 }, stack: stack, uuid: uuid)
                }
            }
            if Date().timeIntervalSince(lastMemory) >= Self.memoryInterval, let mb = Perf.footprintMB() {
                log.record(.memory, mb: mb)
                lastMemory = Date()
            }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    // MARK: MetricKit

    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads { save(payload.jsonRepresentation(), prefix: "metrickit-metrics") }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads { save(payload.jsonRepresentation(), prefix: "metrickit-diagnostics") }
    }

    private func save(_ json: Data, prefix: String) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let url = directory.appendingPathComponent("\(prefix)-\(stamp)-\(UUID().uuidString.prefix(8)).json")
        try? json.write(to: url)
    }
}

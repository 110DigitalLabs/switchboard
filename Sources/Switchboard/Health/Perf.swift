import Foundation
import MetricKit
import os

/// Times an operation three ways at once: a MetricKit signpost (so daily
/// MetricKit payloads aggregate it), a signpost Instruments shows under Points
/// of Interest, and a `span` line in `HealthLog`.
///
///     let span = Perf.begin("restore")
///     defer { span.end() }
///
/// A span that awaits passes `blamesHangs: false`: while it is suspended the
/// main thread runs other work, and a hang there is not the span's doing.
enum Perf {
    static let log = MXMetricManager.makeLogHandle(category: "Perf")

    struct Span {
        let name: StaticString
        let id: OSSignpostID
        let start: SuspendingClock.Instant
        let onMain: Bool

        /// Records the span; returns its length in milliseconds.
        @discardableResult
        func end() -> Double {
            let ms = Perf.milliseconds(start.duration(to: .now))
            mxSignpost(.end, log: Perf.log, name: name, signpostID: id)
            if onMain { Perf.mainSpans.withLock { stack in
                if let index = stack.lastIndex(of: "\(name)") { stack.remove(at: index) }
            } }
            HealthLog.shared.record(.span, name: "\(name)", ms: ms)
            return ms
        }
    }

    static func begin(_ name: StaticString, blamesHangs: Bool = true) -> Span {
        let id = OSSignpostID(log: log)
        mxSignpost(.begin, log: log, name: name, signpostID: id)
        let onMain = blamesHangs && Thread.isMainThread
        if onMain { mainSpans.withLock { $0.append("\(name)") } }
        return Span(name: name, id: id, start: .now, onMain: onMain)
    }

    /// Spans open on the main thread, innermost last; the hang watchdog reads
    /// it from its own thread to say what a hang was doing.
    static let mainSpans = OSAllocatedUnfairLock<[String]>(initialState: [])

    static var currentMainSpan: String? { mainSpans.withLock { $0.last } }

    static func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1000 + Double(attoseconds) / 1e15
    }

    /// Milliseconds from this process's start to now, or nil if the kernel
    /// will not say.
    static func sinceProcessStart(now: Date = Date()) -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let started = info.kp_proc.p_un.__p_starttime
        let start = Double(started.tv_sec) + Double(started.tv_usec) / 1e6
        return (now.timeIntervalSince1970 - start) * 1000
    }

    /// The physical footprint Activity Monitor shows as Memory, in MB.
    static func footprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / 1_048_576
    }
}

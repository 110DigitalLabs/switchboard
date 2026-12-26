import Foundation
import Testing
@testable import Switchboard

struct ThreadStackTests {
    /// A thread parked in `DispatchSemaphore.wait` until `release`.
    private final class ParkedThread: @unchecked Sendable {
        private let parked = DispatchSemaphore(value: 0)
        private let gate = DispatchSemaphore(value: 0)
        private let finished = DispatchSemaphore(value: 0)
        private(set) var port: thread_t = 0

        init() {
            let thread = Thread { [self] in
                port = ThreadStack.currentThread()
                parked.signal()
                gate.wait()
                finished.signal()
            }
            thread.start()
            parked.wait()
            // Let it get into the wait.
            Thread.sleep(forTimeInterval: 0.05)
        }

        func release() {
            gate.signal()
            finished.wait()
        }
    }

    @Test func readsAnotherThreadsStackDownToTheKernel() {
        let parked = ParkedThread()
        defer { parked.release() }
        let frames = ThreadStack.describe(ThreadStack.capture(parked.port))
        #expect(frames.count >= 4, "\(frames)")
        #expect(frames.first?.hasPrefix("libsystem_kernel.dylib +0x") == true, "\(frames)")
        #expect(frames.contains { $0.contains("dispatch_semaphore_wait") }, "\(frames)")
        // The walk got past libdispatch, up to the NSThread that runs the closure.
        #expect(frames.contains { $0.hasPrefix("Foundation ") || $0.contains("NSThread") }, "\(frames)")
    }

    /// What the hang watchdog does: block the main thread, read it from here.
    @Test func readsTheMainThreadWhileItIsBlocked() async {
        let main = DispatchQueue.main.sync { ThreadStack.currentThread() }
        let release = DispatchSemaphore(value: 0)
        let blocked = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            blocked.signal()
            release.wait()
        }
        blocked.wait()
        Thread.sleep(forTimeInterval: 0.05)
        let frames = ThreadStack.describe(ThreadStack.capture(main))
        release.signal()
        #expect(frames.contains { $0.contains("dispatch_semaphore_wait") }, "\(frames)")
        #expect(frames.contains { $0.hasPrefix("libdispatch.dylib ") && $0.contains("main_queue") }, "\(frames)")
    }

    @Test func leavesTheCapturedThreadRunning() {
        let parked = ParkedThread()
        _ = ThreadStack.capture(parked.port)
        parked.release()  // Would block forever if it were still suspended.
    }

    @Test func cannotCaptureItself() {
        #expect(ThreadStack.capture(ThreadStack.currentThread()).isEmpty)
    }

    @Test func namesTheExecutable() {
        let uuid = ThreadStack.executableUUID
        #expect(uuid.flatMap(UUID.init(uuidString:)) != nil)
    }
}

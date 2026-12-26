import Darwin
import Foundation
import MachO

/// Reads another thread's call stack by suspending it, taking its registers
/// and following the frame-pointer chain. Apple's ABIs keep frame pointers,
/// so the chain is there even in Release builds.
///
/// The hang watchdog uses it to say what the main thread was doing. Nothing
/// may allocate while the target is suspended: it could hold the malloc lock.
enum ThreadStack {
    static let maxFrames = 128

    /// The calling thread's Mach port, for another thread to `capture` it.
    static func currentThread() -> thread_t { pthread_mach_thread_np(pthread_self()) }

    /// `thread`'s return addresses, innermost first; empty for the calling
    /// thread, which cannot suspend itself.
    static func capture(_ thread: thread_t, maxFrames: Int = maxFrames) -> [UInt] {
        guard thread != currentThread() else { return [] }
        let buffer = UnsafeMutablePointer<UInt>.allocate(capacity: maxFrames)
        defer { buffer.deallocate() }
        guard thread_suspend(thread) == KERN_SUCCESS else { return [] }
        let count = walk(thread, into: buffer, capacity: maxFrames)
        thread_resume(thread)
        return Array(UnsafeBufferPointer(start: buffer, count: count))
    }

    /// The program counter, then the return address of each frame.
    private static func walk(_ thread: thread_t, into buffer: UnsafeMutablePointer<UInt>, capacity: Int) -> Int {
        guard let (pc, link, start) = registers(thread) else { return 0 }
        var count = 0
        func add(_ address: UInt) {
            let address = strip(address)
            if address != 0, count < capacity { buffer[count] = address; count += 1 }
        }
        add(pc)
        if let link { add(link) }
        var fp = start
        var frame: (UInt, UInt) = (0, 0)  // saved frame pointer, return address
        while fp != 0, fp % UInt(MemoryLayout<UInt>.alignment) == 0, count < capacity {
            var read: vm_size_t = 0
            let result = withUnsafeMutablePointer(to: &frame) {
                vm_read_overwrite(mach_task_self_, vm_address_t(fp), vm_size_t(MemoryLayout<(UInt, UInt)>.size),
                                  vm_address_t(UInt(bitPattern: $0)), &read)
            }
            guard result == KERN_SUCCESS, frame.1 != 0 else { break }
            add(frame.1)
            // The stack grows down: a caller's frame is always above.
            guard frame.0 > fp else { break }
            fp = frame.0
        }
        return count
    }

    /// Program counter, link register (arm64 only) and frame pointer.
    private static func registers(_ thread: thread_t) -> (UInt, UInt?, UInt)? {
        #if arch(arm64)
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(thread, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (UInt(state.__pc), UInt(state.__lr), UInt(state.__fp))
        #elseif arch(x86_64)
        var state = x86_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<x86_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(thread, thread_state_flavor_t(x86_THREAD_STATE64), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (UInt(state.__rip), nil, UInt(state.__rbp))
        #else
        return nil
        #endif
    }

    /// System libraries are arm64e: their saved return addresses carry a
    /// pointer-authentication signature in the high bits.
    private static func strip(_ address: UInt) -> UInt {
        #if arch(arm64)
        address & 0x0000_000F_FFFF_FFFF
        #else
        address
        #endif
    }

    // MARK: Describing

    /// One line per frame: image, offset into it (of the call, for a return
    /// address), and the nearest exported
    /// symbol when the image has one, e.g. `AppKit +0x3a2b1c -[NSView display]+40`.
    /// The app's own functions are mostly unexported in Release; the health
    /// collector names those from the build's dSYM by image and offset.
    static func describe(_ addresses: [UInt]) -> [String] {
        addresses.enumerated().map { index, address in
            // A return address is just past its call: look up the call.
            let lookup = index == 0 ? address : address - 1
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: lookup), &info) != 0, let base = info.dli_fbase else {
                return "? 0x" + String(address, radix: 16)
            }
            let path = info.dli_fname.map { String(cString: $0) } ?? "?"
            let image = path.split(separator: "/").last.map(String.init) ?? path
            var line = "\(image) +0x" + String(lookup - UInt(bitPattern: base), radix: 16)
            if let name = info.dli_sname, let start = info.dli_saddr {
                line += " \(String(cString: name))+\(lookup - UInt(bitPattern: start))"
            }
            return line
        }
    }

    /// The main executable's LC_UUID, which names the dSYM that symbolicates it.
    static let executableUUID: String? = {
        guard let header = _dyld_get_image_header(0) else { return nil }
        var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let load = command.load(as: load_command.self)
            if load.cmd == LC_UUID {
                let uuid = command.load(as: uuid_command.self).uuid
                return UUID(uuid: uuid).uuidString
            }
            command = command.advanced(by: Int(load.cmdsize))
        }
        return nil
    }()
}

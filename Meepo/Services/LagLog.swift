import AppKit

/// Temporary diagnostics for typing lag and lost keys, written to ~/.meepo/lag.log (`tail -f` it while typing):
///   KEY    a key reached meepo late — the main thread was busy when it was pressed
///   STALL  the main thread didn't answer for a while (nothing typed is shown meanwhile)
///   STACK  what the main thread was doing 150 ms into a stall, innermost call first — names as the binary has
///          them (`xcrun swift-demangle` reads them)
///   FOCUS  keys started going to another view — the first keys after a session switch land here if it was slow
/// Nothing here = meepo kept up; the lag is then in claude's own redraw.
@MainActor
enum LagLog {
    private static var keyMonitor: Any?
    private static var watchdog: DispatchSourceTimer?
    private static var lastResponder = ""
    nonisolated private static let queue = DispatchQueue(label: "meepo.lag")
    /// Only touched on `queue`: a ping is out and not answered yet.
    nonisolated(unsafe) private static var waiting = false
    /// Only touched on `queue`: when the ping went out, and whether its stack is already written.
    nonisolated(unsafe) private static var sent: TimeInterval = 0
    nonisolated(unsafe) private static var isStackTaken = false
    /// Set once in `start`, read on `queue`.
    nonisolated(unsafe) private static var mainThread: thread_t = 0
    nonisolated private static let file: FileHandle? = {
        let url = URL.homeDirectory.appending(path: ".meepo/lag.log")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        return handle
    }()

    static func start() {
        write("START pid \(ProcessInfo.processInfo.processIdentifier)")
        mainThread = mach_thread_self()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let late = ProcessInfo.processInfo.systemUptime - event.timestamp
            let responder = event.window?.firstResponder
            let name = responder.map { String(describing: type(of: $0)) } ?? "none"
            let key = event.charactersIgnoringModifiers ?? "?"
            if name != lastResponder {
                write("FOCUS \(lastResponder.isEmpty ? "-" : lastResponder) → \(name) key \(key.debugDescription)")
                lastResponder = name
            }
            if late > 0.03 { write("KEY \(ms(late)) late in \(name) key \(key.debugDescription)") }
            return event
        }
        // Pings the main thread every 50 ms from the side; a ping answered late = the main thread was stuck that long.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler { @Sendable in
            if waiting {
                if !isStackTaken, ProcessInfo.processInfo.systemUptime - sent > 0.15 {
                    isStackTaken = true
                    write("STACK " + mainStack().joined(separator: " < "))
                }
                return
            }
            (waiting, isStackTaken) = (true, false)
            let sent = ProcessInfo.processInfo.systemUptime
            Self.sent = sent
            DispatchQueue.main.async {
                let stuck = ProcessInfo.processInfo.systemUptime - sent
                queue.async { waiting = false }
                if stuck > 0.1 { write("STALL \(ms(stuck))") }
            }
        }
        timer.resume()
        watchdog = timer
    }

    /// The main thread's calls right now. It is stopped while its frames are read, and nothing may allocate
    /// meanwhile: it may be holding malloc's lock.
    nonisolated private static func mainStack() -> [String] {
        #if arch(arm64)
        var addresses = [UInt](repeating: 0, count: 48)
        var found = 0
        guard thread_suspend(mainThread) == KERN_SUCCESS else { return ["can't stop the main thread"] }
        var state = arm_thread_state64_t()
        var size = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(size)) { thread_get_state(mainThread, ARM_THREAD_STATE64, $0, &size) }
        }
        if result == KERN_SUCCESS {
            addresses.withUnsafeMutableBufferPointer { buffer in
                buffer[0] = UInt(state.__pc)
                found = 1
                // Each frame starts with the caller's frame and the address to return to; frames only go up the stack.
                var frame = UInt(state.__fp)
                while found < buffer.count, frame % 16 == 0, let pair = UnsafePointer<UInt>(bitPattern: frame), pair[1] != 0 {
                    buffer[found] = pair[1]
                    found += 1
                    guard pair[0] > frame else { break }
                    frame = pair[0]
                }
            }
        }
        thread_resume(mainThread)
        return addresses.prefix(found).map { address in
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let image = info.dli_fname else { return String(address, radix: 16) }
            let name = info.dli_sname.map { String(cString: $0) } ?? "?"
            // Offset in the image as well: `atos -o Meepo -l 0 <offset>` gives the line when the name alone is not enough.
            let offset = address - UInt(bitPattern: info.dli_fbase)
            return "\(name) (\(URL(filePath: String(cString: image)).lastPathComponent)+0x\(String(offset, radix: 16)))"
        }
        #else
        return []
        #endif
    }

    nonisolated private static func ms(_ seconds: TimeInterval) -> String { "\(Int(seconds * 1000)) ms" }

    nonisolated private static func write(_ line: String) {
        let stamp = Date.now.formatted(.iso8601.time(includingFractionalSeconds: true))
        let data = Data("\(stamp) \(line)\n".utf8)
        queue.async { try? file?.write(contentsOf: data) }
    }
}

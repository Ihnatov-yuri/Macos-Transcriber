import AppKit
import Darwin
import Foundation

/// Notices when the main thread stops answering, which is what a frozen
/// window or a beachball is, and says what it was doing.
///
/// A helper thread asks the main queue for an answer several times a second.
/// When none comes within `captureAfter`, it takes the main thread's call
/// stack; when the answer finally arrives, a freeze of `threshold` or longer
/// is reported with its length and that stack. In the app the report is a
/// WARN line in transcriberr.log, so `scripts/field-report.sh` lists the
/// freezes met in real use before every release.
nonisolated final class HangWatch: @unchecked Sendable {
    struct Hang: Sendable {
        let seconds: Double
        /// Innermost first; symbol names where the binary still has them.
        let frames: [String]
    }

    /// The app's own watch, started once at launch.
    static let shared = HangWatch(onlyWhileActive: true) { hang in
        AppLog.warn("hang", HangWatch.describe(hang))
    }

    let threshold: Double
    let captureAfter: Double
    private let report: @Sendable (Hang) -> Void
    private var started = false
    private var stopped = false
    private let lock = NSLock()
    /// Reports per launch: a loop of freezes must not fill the log.
    private var budget = 60

    private var mainThread = thread_act_t(0)
    private var stackLow: UInt = 0
    private var stackHigh: UInt = 0
    private static let maxFrames = 64
    private static let pause = 0.1
    private let buffer = UnsafeMutablePointer<UInt>.allocate(capacity: HangWatch.maxFrames)

    /// The app's own watch only asks while Transcriberr is the app in
    /// front: that is when a freeze is felt, and an app in the background
    /// should not wake several times a second for nothing.
    private let onlyWhileActive: Bool
    private var active = true

    init(threshold: Double = 0.5, captureAfter: Double = 0.3, onlyWhileActive: Bool = false,
         report: @escaping @Sendable (Hang) -> Void) {
        self.threshold = threshold
        self.captureAfter = captureAfter
        self.onlyWhileActive = onlyWhileActive
        self.report = report
    }

    deinit { buffer.deallocate() }

    /// On the main thread: it is the thread that is watched.
    @MainActor
    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        let me = pthread_self()
        mainThread = pthread_mach_thread_np(me)
        // The stack grows down from `stackaddr`.
        stackHigh = UInt(bitPattern: pthread_get_stackaddr_np(me))
        stackLow = stackHigh - UInt(pthread_get_stacksize_np(me))
        if onlyWhileActive {
            active = NSApplication.shared.isActive
            let center = NotificationCenter.default
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setActive(true)
            }
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setActive(false)
            }
        }
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = "HangWatch"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.lock(); stopped = true; lock.unlock()
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    private var isActive: Bool { lock.lock(); defer { lock.unlock() }; return active }
    private func setActive(_ value: Bool) { lock.lock(); active = value; lock.unlock() }

    private func loop() {
        while !isStopped {
            guard isActive else { Thread.sleep(forTimeInterval: 1); continue }
            let answered = DispatchSemaphore(value: 0)
            let asked = DispatchTime.now()
            DispatchQueue.main.async { answered.signal() }
            var frames: [UInt] = []
            if answered.wait(timeout: .now() + captureAfter) == .timedOut {
                frames = captureMainStack()
                // However long it takes: uptime, so a sleeping Mac is not a freeze.
                answered.wait()
            }
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - asked.uptimeNanoseconds) / 1e9
            // The freeze may have begun up to one pause before the ping that
            // met it, so the measured length is short by up to that much.
            if seconds >= threshold - Self.pause, !frames.isEmpty, takeBudget() {
                report(Hang(seconds: seconds, frames: frames.map(Self.symbol)))
            }
            Thread.sleep(forTimeInterval: Self.pause)
        }
    }

    private func takeBudget() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard budget > 0 else { return false }
        budget -= 1
        return true
    }

    /// The main thread's return addresses, innermost first. Nothing between
    /// suspend and resume may allocate or take a lock: the suspended thread
    /// may hold the allocator's.
    private func captureMainStack() -> [UInt] {
        #if arch(arm64)
        var count = 0
        // Before the suspend: the first use of a type can take a runtime lock.
        var state = arm_thread_state64_t()
        var size = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        guard thread_suspend(mainThread) == KERN_SUCCESS else { return [] }
        let kr = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(size)) {
                thread_get_state(mainThread, ARM_THREAD_STATE64, $0, &size)
            }
        }
        if kr == KERN_SUCCESS {
            buffer[0] = UInt(state.__pc); count = 1
            var fp = UInt(state.__fp)
            // A frame record is two words: the caller's frame pointer and
            // the return address. Only followed while it stays on the stack.
            while count < Self.maxFrames, fp >= stackLow, fp &+ 16 <= stackHigh, fp & 7 == 0 {
                let record = UnsafePointer<UInt>(bitPattern: fp)!
                let next = record[0], ret = record[1]
                if ret == 0 { break }
                buffer[count] = ret; count += 1
                if next <= fp { break }
                fp = next
            }
        }
        thread_resume(mainThread)
        return (0..<count).map { buffer[$0] & 0x0000_007f_ffff_ffff }
        #else
        return []
        #endif
    }

    /// "function (Image)" for an address, or "Image+offset" when the binary
    /// has no name for it.
    static func symbol(_ address: UInt) -> String {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 else {
            return String(format: "0x%lx", address)
        }
        let image = info.dli_fname.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? "?"
        guard let name = info.dli_sname else {
            let base = UInt(bitPattern: info.dli_fbase)
            return String(format: "%@+0x%lx", image, address - base)
        }
        return "\(demangled(String(cString: name))) (\(image))"
    }

    static func demangled(_ name: String) -> String {
        guard name.hasPrefix("$s") || name.hasPrefix("_$s") else { return name }
        guard let out = name.withCString({ swift_demangle($0, UInt(strlen($0)), nil, nil, 0) }) else { return name }
        defer { free(out) }
        return String(cString: out)
    }

    /// One log line: the length, then the frames worth reading. The run
    /// loop and SwiftUI's own plumbing say nothing about the cause, so the
    /// app's own frames lead and the innermost few system frames follow.
    static func describe(_ hang: Hang, appImage: String = "Transcriberr") -> String {
        let own = hang.frames.filter { $0.hasSuffix("(\(appImage))") || $0.hasPrefix("\(appImage)+") }
            .map { short($0, appImage: appImage) }
        let inner = hang.frames.prefix(4).map { short($0, appImage: appImage) }
        var seen = Set<String>()
        let parts = (Array(own.prefix(8)) + inner).filter { seen.insert($0).inserted }
        return String(format: "the window did not respond for %.1f s — in: ", hang.seconds)
            + (parts.isEmpty ? "(no stack)" : parts.joined(separator: " < "))
    }

    /// Drops the module prefix, the argument list and the image of an app
    /// frame: "Transcriberr.RecordingRepository.split(_:at:) async throws -> …
    /// (Transcriberr)" reads "RecordingRepository.split".
    static func short(_ frame: String, appImage: String) -> String {
        var s = frame
        if s.hasSuffix(" (\(appImage))") { s.removeLast(appImage.count + 3) }
        s = s.replacingOccurrences(of: "\(appImage).", with: "")
        if let paren = s.firstIndex(of: "("), paren != s.startIndex,
           !s.hasPrefix("closure"), !s.hasPrefix("partial"), !s.hasPrefix("(") {
            s = String(s[..<paren])
        }
        return s.count > 90 ? String(s.prefix(90)) + "…" : s
    }
}

@_silgen_name("swift_demangle")
private nonisolated func swift_demangle(_ mangled: UnsafePointer<CChar>?, _ length: UInt,
                                        _ output: UnsafeMutablePointer<CChar>?,
                                        _ outputSize: UnsafeMutablePointer<UInt>?,
                                        _ flags: UInt32) -> UnsafeMutablePointer<CChar>?

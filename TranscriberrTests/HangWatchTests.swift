import XCTest
@testable import Transcriberr

/// The freeze detector: a blocked main thread is noticed, timed and named.
final class HangWatchTests: XCTestCase {

    @inline(never)
    private func blockTheMainThread(for seconds: Double) {
        Thread.sleep(forTimeInterval: seconds)
        // Something after the sleep, so it is not a tail call that drops this frame.
        blocked += 1
    }
    private var blocked = 0

    func testABlockedMainThreadIsReportedWithItsStack() throws {
        let got = expectation(description: "a freeze is reported")
        got.assertForOverFulfill = false
        let box = Box()
        let watch = HangWatch(threshold: 0.4, captureAfter: 0.2) { hang in
            box.set(hang); got.fulfill()
        }
        watch.start()
        defer { watch.stop() }
        // Let the watch settle into its loop, then freeze.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        blockTheMainThread(for: 0.9)
        wait(for: [got], timeout: 5)
        let hang = try XCTUnwrap(box.get())
        XCTAssertGreaterThanOrEqual(hang.seconds, 0.4)
        XCTAssertLessThan(hang.seconds, 3)
        #if arch(arm64)
        XCTAssertGreaterThan(hang.frames.count, 3)
        XCTAssertTrue(hang.frames.contains { $0.contains("blockTheMainThread") },
                      "the function that blocked is in the stack: \(hang.frames.prefix(12))")
        #endif
    }

    func testAResponsiveMainThreadIsNotReported() {
        let none = expectation(description: "no report")
        none.isInverted = true
        // A generous threshold: a loaded machine can hold this thread a moment.
        let watch = HangWatch(threshold: 2, captureAfter: 1) { _ in none.fulfill() }
        watch.start()
        defer { watch.stop() }
        // Short pieces of work with the run loop turning in between.
        for _ in 0..<10 {
            Thread.sleep(forTimeInterval: 0.05)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        wait(for: [none], timeout: 0.3)
    }

    func testTheLogLineLeadsWithTheAppsOwnFrames() {
        let hang = HangWatch.Hang(seconds: 1.84, frames: [
            "__semwait_signal (libsystem_kernel.dylib)",
            "nanosleep (libsystem_c.dylib)",
            "Transcriberr.RecordingRepository.writeWav(_: [Swift.ArraySlice<Swift.Float>], to: Foundation.URL) throws -> () (Transcriberr)",
            "Transcriberr.RecordingRepository.split(_: Transcriberr.Recording, at: Swift.Double) async throws -> () (Transcriberr)",
            "CFRunLoopRunSpecific (CoreFoundation)",
        ])
        let line = HangWatch.describe(hang)
        XCTAssertTrue(line.hasPrefix("the window did not respond for 1.8 s — in: RecordingRepository.writeWav < RecordingRepository.split"), line)
        XCTAssertTrue(line.contains("__semwait_signal"), "the innermost system frames follow")
        XCTAssertFalse(line.contains("Swift.ArraySlice"), "argument lists are left out")
        XCTAssertEqual(HangWatch.describe(.init(seconds: 2, frames: [])), "the window did not respond for 2.0 s — in: (no stack)")
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var hang: HangWatch.Hang?
        func set(_ h: HangWatch.Hang) { lock.lock(); if hang == nil { hang = h }; lock.unlock() }
        func get() -> HangWatch.Hang? { lock.lock(); defer { lock.unlock() }; return hang }
    }
}

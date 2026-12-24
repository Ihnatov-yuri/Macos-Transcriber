import AppKit
import AVFoundation
import SwiftData
import SwiftUI
import XCTest
@testable import Transcriberr

/// The Library's start times, the speaker labels in copies and exports, and
/// the Space key.
final class LibraryReadingTests: XCTestCase {
    private let stop: Int64 = 1_792_141_249_000

    private func start(_ file: String, minutes: Double) -> Double {
        MeetingContext.shownStart(audioPath: "/r/\(file)", createdAtMillis: stop, duration: minutes * 60)
            .timeIntervalSince1970 * 1000
    }

    func testStartNotStopIsShown() {
        let began = stop - 1_800_000
        XCTAssertEqual(start("meeting_\(began)_AB12.m4a", minutes: 28), Double(began))
        XCTAssertEqual(start("Recording_2020-01-01_10-00-00-AB12.m4a", minutes: 30), Double(began))
        XCTAssertEqual(start("split_1792150000000_a_AB12.m4a", minutes: 30), Double(began))
        XCTAssertEqual(start("merged_1792150000000_AB12.m4a", minutes: 30), Double(began))
        // Imported: only the time of the import is known.
        XCTAssertEqual(start("interview.m4a", minutes: 30), Double(stop))
        XCTAssertEqual(start("split_1_a.m4a", minutes: .nan), Double(stop))
    }

    /// A paused recording is longer than its audio, and a recovered or
    /// imported one's row does not hold its stop: the stored start wins.
    func testStoredStartWins() throws {
        let rec = Recording(title: "T", audioPath: "/r/Recording_2020-01-01_10-00-00-AB12.m4a",
                            createdAtMillis: stop, durationSeconds: 600)
        rec.startedAtMillis = stop - 3_900_000
        XCTAssertEqual(rec.startedAt.timeIntervalSince1970 * 1000, Double(stop - 3_900_000))
    }

    func testUnnamedSpeakersReadAsOnScreen() {
        XCTAssertEqual(SpeakerLabel.shown(nil, key: "SPEAKER_01"), SpeakerLabel.display(nil, key: "SPEAKER_01"))
        XCTAssertEqual(SpeakerLabel.shown("Kees", key: "SPEAKER_01"), "Kees")
        XCTAssertEqual(SpeakerLabel.shown("Kees", key: nil), "Kees")
        XCTAssertNil(SpeakerLabel.shown(nil, key: nil))
        XCTAssertNil(SpeakerLabel.shown("", key: ""))
        XCTAssertEqual(SpeakerLabel.exported(nil, key: "SPEAKER_01"), "Speaker 2")
    }

    func testExportsCarryNoRawSpeakerKeys() {
        let segs = [Segment(startSeconds: 0, endSeconds: 2, text: "Hello", speaker: "SPEAKER_01"),
                    Segment(startSeconds: 2, endSeconds: 3, text: "Hi")]
        let vtt = TranscriptExporter.vttText(segments: segs)
        XCTAssertTrue(vtt.contains("<v Speaker 2>Hello"), vtt)
        let md = TranscriptExporter.markdownText(title: "T", date: Date(), durationSeconds: 3, segments: segs)
        XCTAssertTrue(md.contains("**Speaker 2:** Hello"), md)
        XCTAssertTrue(md.contains("`0:02` Hi"), md)
    }

    @MainActor
    func testSpaceIsLeftToTextFieldsAndControls() {
        func takes(_ r: NSResponder?, key: UInt16 = 49, mods: NSEvent.ModifierFlags = [],
                   sheet: Bool = false, full: Bool = false) -> Bool {
            SpaceKey.takes(keyCode: key, modifiers: mods, responder: r, hasSheet: sheet, fullKeyboardAccess: full)
        }
        let editing = NSTextView(), reading = NSTextView()
        reading.isEditable = false
        XCTAssertTrue(takes(nil))
        XCTAssertTrue(takes(reading))
        XCTAssertTrue(takes(NSView()))
        XCTAssertFalse(takes(editing))
        XCTAssertFalse(takes(NSButton()))
        XCTAssertFalse(takes(NSView(), full: true), "Space presses the control the keyboard is on")
        XCTAssertFalse(takes(nil, sheet: true))
        XCTAssertFalse(takes(nil, mods: .command))
        XCTAssertFalse(takes(nil, key: 36))
        XCTAssertTrue(takes(nil, mods: .capsLock))
    }

    /// Scrolling away during playback used to last until the next line.
    @MainActor
    func testPlaybackLeavesAReaderWhereTheyScrolled() async throws {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("silence-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        try writeSilence(seconds: 60, to: wav)

        let schema = Schema(TranscriberrSchema.models)
        let store = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let recording = Recording(title: "T", audioPath: wav.path, durationSeconds: 60)
        store.mainContext.insert(recording)
        recording.segments = (0..<120).map {
            Segment(startSeconds: Double($0) / 2, endSeconds: Double($0) / 2 + 0.4, text: "Line \($0)", speaker: "SPEAKER_00")
        }
        let player = AudioPlayerController()
        player.load(url: wav)
        defer { player.pause() }

        let pane = TranscriptPane(recording: recording, player: player, proseMode: false,
                                  showTimestamps: true, style: .verbatim)
            .frame(width: 500, height: 400).modelContainer(store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: pane)
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .seconds(1))
        let scroll = try XCTUnwrap(scrollView(in: XCTUnwrap(window.contentView)))
        func offset() -> CGFloat { scroll.contentView.bounds.origin.y }

        // Follows: the playing line is kept in view.
        player.play()
        player.seek(to: 20)
        try await Task.sleep(for: .seconds(1.5))
        guard player.currentTime > 20.3 else { throw XCTSkip("no playback on this machine") }
        XCTAssertGreaterThan(offset(), 300)

        // The user scrolls to the top: several lines later it is still there.
        for _ in 0..<60 {
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                              wheel1: 200, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        }
        try await Task.sleep(for: .seconds(0.3))
        let reading = offset()
        XCTAssertLessThan(reading, 300)
        let before = player.currentTime
        try await Task.sleep(for: .seconds(2))
        XCTAssertGreaterThan(player.currentTime, before + 1)
        XCTAssertEqual(offset(), reading, accuracy: 2)

        // The file replaced under an open recording (compression after Stop)
        // is not a jump someone asked for.
        let jumps = player.jumpCount
        player.load(url: wav, startAt: player.currentTime, resumePlaying: true)
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.jumpCount, jumps)
        XCTAssertEqual(offset(), reading, accuracy: 2)

        // A seek picks the playing line up again.
        player.seek(to: 30)
        try await Task.sleep(for: .seconds(1))
        XCTAssertGreaterThan(offset(), 300)
    }

    @MainActor
    private func scrollView(in view: NSView) -> NSScrollView? {
        if let s = view as? NSScrollView { return s }
        for child in view.subviews { if let s = scrollView(in: child) { return s } }
        return nil
    }

    private func writeSilence(seconds: Double, to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }
}

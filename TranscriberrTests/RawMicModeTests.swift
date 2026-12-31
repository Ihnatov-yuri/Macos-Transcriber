import XCTest
import AVFoundation
@testable import Transcriberr

/// The built-in mic turns into a raw array 34 dB quieter while a call app
/// uses it with voice processing; a 37-minute meeting lost all of the
/// user's words that way (31 December 2026).
final class RawMicModeTests: XCTestCase {
    private let rate = 16_000

    /// `on` seconds of tone at `db` dBFS every 10 s, over a quiet floor.
    private func track(seconds: Int, db: Float, on: Int, offset: Int = 0, floorDB: Float = -88) -> [Float] {
        let amp = pow(10, db / 20) * Float(2).squareRoot(), low = pow(10, floorDB / 20) * Float(2).squareRoot()
        return (0..<(seconds * rate)).map { i in
            let s = (i / rate + 10 - offset) % 10
            return (s < on ? amp : low) * sin(2 * .pi * 220 * Float(i % rate) / Float(rate))
        }
    }

    func testAQuietRawTrackIsRestoredToSpeechLevel() {
        var mic = track(seconds: 120, db: -52, on: 3)
        let sys = track(seconds: 120, db: -18, on: 4, offset: 5, floorDB: -90)
        XCTAssertTrue(RawMicMode.restoreSaved(&mic, sys: sys))
        let spoken = VoiceActivity.rms(mic[0..<(2 * rate)])
        XCTAssertEqual(20 * log10(spoken), -18, accuracy: 0.5)
        XCTAssertFalse(RawMicMode.needsRestoring(mic: mic, sys: sys), "restored once, never twice")
    }

    func testANormalMicIsLeftAlone() {
        let sys = track(seconds: 120, db: -18, on: 4, offset: 5, floorDB: -90)
        var mic = track(seconds: 120, db: -25, on: 3)
        let before = mic
        XCTAssertFalse(RawMicMode.restoreSaved(&mic, sys: sys))
        XCTAssertEqual(mic, before)
    }

    /// Mostly listening, with one normal sentence: a normal mic.
    func testOneSentenceAtNormalLevelMeansANormalMic() {
        var mic = track(seconds: 120, db: -52, on: 3)
        let loud = track(seconds: 4, db: -25, on: 4)
        mic.replaceSubrange(0..<loud.count, with: loud)
        XCTAssertFalse(RawMicMode.needsRestoring(mic: mic, sys: [Float](repeating: 0, count: mic.count)))
    }

    /// A normal mic hearing only the speakers, or nothing but its own noise,
    /// must not have either turned up into words.
    func testEchoAndNoiseAloneAreNotTurnedUp() {
        let sys = track(seconds: 120, db: -18, on: 4)
        XCTAssertFalse(RawMicMode.needsRestoring(mic: track(seconds: 120, db: -50, on: 4), sys: sys), "echo")
        let silent = [Float](repeating: 0, count: 120 * rate)
        XCTAssertFalse(RawMicMode.needsRestoring(mic: track(seconds: 120, db: -58, on: 10), sys: silent), "steady noise")
        XCTAssertFalse(RawMicMode.needsRestoring(mic: silent, sys: silent), "digital silence")
        XCTAssertFalse(RawMicMode.needsRestoring(mic: [], sys: []))
    }

    func testOnlyTheBuiltInArrayIsRaw() {
        XCTAssertTrue(RawMicMode.isRaw(channels: 3, builtIn: true))
        XCTAssertFalse(RawMicMode.isRaw(channels: 1, builtIn: true))
        XCTAssertFalse(RawMicMode.isRaw(channels: 4, builtIn: false), "a USB interface")
    }

    func testRestoringNeverPassesFullScaleAndKeepsQuietSoundsLinear() {
        XCTAssertEqual(RawMicMode.restore(0.004), 0.004 * RawMicMode.gain, accuracy: 1e-4)
        for x: Float in [0.02, 0.1, 1, -0.02, -1] { XCTAssertLessThanOrEqual(abs(RawMicMode.restore(x)), 1) }
        XCTAssertLessThan(RawMicMode.restore(-0.1), 0)
    }

    func testAMacWhoseArrayIsAlreadyLoudIsLeftAlone() {
        var c = RawMicMode.LevelCheck()
        for _ in 0..<150 { _ = c.needsGain(rms: 0.03, seconds: 0.01) }
        XCTAssertTrue(c.needsGain(rms: 0.03, seconds: 0.01), "not yet 2 s")
        for _ in 0..<60 { _ = c.needsGain(rms: 0.03, seconds: 0.01) }
        XCTAssertFalse(c.needsGain(rms: 0.0001, seconds: 0.01))
    }

    func testDeskKnocksOverADayDoNotSwitchItOff() {
        var c = RawMicMode.LevelCheck()
        for _ in 0..<500 {
            _ = c.needsGain(rms: 0.03, seconds: 0.1)
            for _ in 0..<30 { _ = c.needsGain(rms: 0.002, seconds: 1) }
        }
        XCTAssertTrue(c.needsGain(rms: 0.002, seconds: 0.01))
    }

    func testCaptureDownmixRestoresTheRawArrayOnly() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 480))
        buf.frameLength = 480
        for c in 0..<3 { for i in 0..<480 { buf.floatChannelData![c][i] = 0.002 } }
        let plain = try XCTUnwrap(WavRecorder.downmixToMono(buf))
        XCTAssertEqual(plain.floatChannelData![0][100], 0.002, accuracy: 1e-5)
        let restored = try XCTUnwrap(WavRecorder.downmixToMono(buf, rawArray: true))
        XCTAssertEqual(restored.floatChannelData![0][100], 0.002 * RawMicMode.gain, accuracy: 1e-3)
    }

    /// AVAudioEngine keeps one channel while the device is in its raw mode.
    func testAOneChannelCaptureIsRestoredToo() throws {
        let f = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 480))
        buf.frameLength = 480
        for i in 0..<480 { buf.floatChannelData![0][i] = 0.002 }
        let restored = try XCTUnwrap(WavRecorder.downmixToMono(buf, rawArray: true))
        XCTAssertEqual(restored.floatChannelData![0][100], 0.002 * RawMicMode.gain, accuracy: 1e-3)
        XCTAssertEqual(buf.floatChannelData![0][100], 0.002, "the engine's own buffer is not touched")
    }

    /// The call ends while we record: a buffer already at normal level must
    /// not be raised on top.
    func testABufferAtNormalLevelIsNotRaised() {
        var c = RawMicMode.LevelCheck()
        XCTAssertTrue(c.needsGain(rms: 0.002, seconds: 0.085))
        XCTAssertFalse(c.needsGain(rms: 0.1, seconds: 0.085))
        XCTAssertTrue(c.needsGain(rms: 0.002, seconds: 0.085))
    }

    /// Re-run brings the voice back in playback too, and leaves the audio of
    /// every other meeting alone.
    func testTheSavedMixIsRebuiltOnlyForARawMic() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rawmic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sys = track(seconds: 60, db: -18, on: 4, offset: 5, floorDB: -90)
        let raw = track(seconds: 60, db: -52, on: 3), normal = track(seconds: 60, db: -25, on: 3)
        for (name, mic, repaired) in [("raw", raw, true), ("normal", normal, false)] {
            let main = dir.appendingPathComponent("\(name).wav")
            try write(zip(mic, sys).map(+), to: main)
            try write(mic, to: dir.appendingPathComponent("\(name).mic.wav"))
            try write(sys, to: dir.appendingPathComponent("\(name).sys.wav"))
            let before = try Data(contentsOf: dir.appendingPathComponent("\(name).mic.wav"))
            let out = await MeetingMixRebuilder.rebuildMix(mainURL: main, onlyIfMicWasRaw: true)
            XCTAssertEqual(out != nil, repaired, name)
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("\(name).mic.wav")), before, "the mic track is never changed")
            guard repaired else { continue }
            let mix = try await AudioDecoder().decodeAll(file: main)
            XCTAssertGreaterThan(20 * log10(VoiceActivity.rms(mix[(20 * rate)..<(22 * rate)])), -30, "the user is audible")
        }
    }

    private func write(_ x: [Float], to url: URL) throws {
        let f = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: f.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(x.count)))
        buf.frameLength = AVAudioFrameCount(x.count)
        x.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: x.count) }
        try file.write(from: buf)
    }
}

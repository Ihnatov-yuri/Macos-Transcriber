import AVFoundation
import CoreAudio
import Synchronization

/// The Mac's built-in microphone while another app uses it with macOS voice
/// processing (a call in Firefox, for one).
///
/// Normally the device is one channel, already processed and at speech level.
/// The moment any app opens it with voice processing, macOS switches the
/// device itself: every other app now gets the raw three-capsule array,
/// 32-35 dB quieter (measured on a MacBook Pro: room tone −57 → −89 dBFS,
/// back again when the other app stops). At that level the user's speech is
/// at −55 dBFS, under every speech floor in the app, and a 37-minute meeting
/// came out without a word of theirs.
///
/// Capture gives the lost level back where the samples come in, so the live
/// mix, captions, tracks and transcript all see the usual microphone. The
/// switch can happen in the middle of a recording, so it is decided per
/// buffer. Recordings made before this existed are caught by `restoreSaved`.
nonisolated enum RawMicMode {
    /// What the raw array loses against the processed microphone.
    static let lostDB: Float = 34
    static let gain: Float = 50.12   // 10^(34/20)

    /// A buffer read from the device itself (the meeting aggregate) says so by
    /// its channel count, from the first buffer after the switch.
    static func isRaw(channels: Int, builtIn: Bool) -> Bool { builtIn && channels >= 3 }

    /// The built-in mic right now. For AVAudioEngine capture, which keeps
    /// handing out one channel at the raw level, so the device has to be asked.
    static func isRawNow(_ device: AudioDeviceID) -> Bool {
        AudioInputDevices.inputStreamChannelCounts(device).contains { $0 >= 3 }
    }

    /// The level restored, with a soft ceiling: a knock on the desk at raw
    /// level would otherwise be far past full scale.
    static func restore(_ x: Float) -> Float {
        let y = x * gain, a = abs(y)
        guard a > 0.7 else { return y }
        return (y < 0 ? -1 : 1) * (0.7 + 0.3 * tanhf((a - 0.7) / 0.3))
    }

    // MARK: - Live

    /// Whether this Mac's array really is quiet. Measured on one model only,
    /// so a Mac whose array already arrives at speech level is noticed
    /// (2 s of raw sound above −34 dBFS, which would be full scale after the
    /// gain) and left alone from then on. Quiet time drains the count, so
    /// desk knocks over a long day never add up.
    struct LevelCheck {
        static let loudRMS: Float = 0.02
        /// A buffer this loud (−26 dBFS) is not from the raw array: one at
        /// normal level caught just as the mic switched back.
        static let normalRMS: Float = 0.05
        private(set) var alreadyLoud = false
        private var loudSeconds = 0.0

        /// Feed one raw buffer; true when it needs the gain.
        mutating func needsGain(rms: Float, seconds: Double) -> Bool {
            guard !alreadyLoud else { return false }
            loudSeconds = rms > Self.loudRMS ? loudSeconds + seconds : max(0, loudSeconds - seconds * 0.1)
            if loudSeconds >= 2 { alreadyLoud = true }
            return !alreadyLoud && rms <= Self.normalRMS
        }
    }

    private static let check = Mutex((level: LevelCheck(), announced: false))

    /// Restore one captured mono buffer in place. For a buffer `isRaw` said
    /// yes to.
    static func restoreLive(_ samples: UnsafeMutableBufferPointer<Float>, sampleRate: Double) {
        guard !samples.isEmpty, sampleRate > 0 else { return }
        var sq: Float = 0
        for v in samples { sq += v * v }
        let rms = (sq / Float(samples.count)).squareRoot()
        let (needed, first) = check.withLock { state -> (Bool, Bool) in
            let needed = state.level.needsGain(rms: rms, seconds: Double(samples.count) / sampleRate)
            defer { if needed { state.announced = true } }
            return (needed, needed && !state.announced)
        }
        guard needed else { return }
        if first {
            AppLog.info("audio", "another app uses the built-in mic with voice processing: raw array, level restored by \(Int(lostDB)) dB")
        }
        for i in samples.indices { samples[i] = restore(samples[i]) }
    }

    /// The device to ask `isRawNow` about for an engine capturing from the
    /// built-in mic, nil for any other. With voice processing on in our own
    /// engine the samples are processed ones, at full level.
    static func builtInDevice(of input: AVAudioInputNode) -> AudioDeviceID? {
        guard !input.isVoiceProcessingEnabled else { return nil }
        var id = input.auAudioUnit.deviceID
        // Following the system default, the engine can sit on macOS's private
        // aggregate around it instead of on the microphone itself.
        if AudioInputDevices.transportType(id) == kAudioDeviceTransportTypeAggregate,
           let behind = AudioInputDevices.systemDefault() { id = behind.id }
        return AudioInputDevices.transportType(id) == kAudioDeviceTransportTypeBuiltIn ? id : nil
    }

    // MARK: - Saved recordings

    /// Whether a saved mic track was recorded in this mode without the level
    /// being restored. The file does not say, so it has to look like it all
    /// through: never at normal speech level, yet at least 10 s of sound,
    /// while the call was silent, well above the track's own quiet. A normal
    /// mic whose user only listened fails that: it has either a few loud
    /// moments or nothing but noise. Checked against 111 meetings of October
    /// to December 2026: it picks the two that were recorded this way.
    static func needsRestoring(mic: [Float], sys: [Float]) -> Bool {
        let frame = Int(VoiceActivity.sampleRate / 10)
        let n = min(mic.count, sys.count) / frame
        guard n >= 200 else { return false }
        func levels(_ x: [Float]) -> [Float] {
            (0..<n).map { 20 * log10(max(1e-7, VoiceActivity.rms(x[($0 * frame)..<(($0 + 1) * frame)]))) }
        }
        let m = levels(mic), s = levels(sys)
        // 3 s in all at normal level: not this mode.
        let loudest = m.sorted(by: >)
        guard loudest[30] < -42 else { return false }
        // The user, not the speakers: only while the call is silent, half a
        // second either side.
        var own: [Float] = []
        for i in 0..<n where !s[max(0, i - 4)...min(n - 1, i + 4)].contains(where: { $0 > -50 }) { own.append(m[i]) }
        guard own.count > 100 else { return false }
        own.sort(by: >)
        let quiet = loudest[n * 9 / 10]
        return own[100] > -60 && own[100] > quiet + 20
    }

    /// Restore a decoded mic track in memory when it needs it; the file on
    /// disk stays as recorded.
    @discardableResult
    static func restoreSaved(_ mic: inout [Float], sys: [Float]) -> Bool {
        guard needsRestoring(mic: mic, sys: sys) else { return false }
        for i in mic.indices { mic[i] = restore(mic[i]) }
        AppLog.info("audio", "mic track recorded from the raw built-in array: level restored by \(Int(lostDB)) dB")
        return true
    }
}

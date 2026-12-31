import Foundation
@preconcurrency import AVFoundation
import Observation

/// Microphone capture for dictation: the same input chain as `WavRecorder`
/// (hand-rolled mono downmix, one continuous 16 kHz resampler, optional
/// Apple voice processing) but everything stays in memory — an utterance is
/// seconds, not hours, and it is transcribed the instant the key is released.
///
/// Voice processing is created at `start()` and torn down at `stop()`, never
/// kept warm: the moment the voice-processing unit exists in the process,
/// coreaudiod ducks every other app's output by 15 dB (measured:
/// `_DuckClientVolumeScalar … to 0.177828`), and only disabling it lifts the
/// duck — `engine.stop()` alone does not. Keeping it prewarmed would make the
/// Mac quieter for as long as the app runs.
///
/// Also tracks voice activity so toggle mode can flush a passage at every
/// pause. No actor isolation on the type (see `WavRecorder`): explicitly
/// `nonisolated`, since the module default is the main actor.
@Observable
nonisolated final class UtteranceCapture: @unchecked Sendable {
    nonisolated static let sampleRate: Double = 16_000

    private(set) var isRunning = false
    private(set) var level: Float = 0
    private(set) var peakHistory: [Float] = Array(repeating: 0, count: 48)
    private(set) var elapsedSeconds: Double = 0
    /// True once the tap has delivered its first buffer this session. The
    /// engine being started is not the same as audio flowing: a Bluetooth
    /// mic takes a few hundred milliseconds more, and a session that ends
    /// before this flips has nothing to recognize.
    private(set) var audioArrived = false
    /// Fired on the main actor when the first buffer of a session lands —
    /// the honest "you can speak now" moment.
    var onAudioArrived: (@MainActor () -> Void)?

    /// `var`, not `let`: an AVAudioEngine cannot let go of an input device
    /// once its input node has been used — Apple's own answer to that is to
    /// throw the engine away and build another. Which is the only way to hand
    /// a Bluetooth headset back its stereo profile after a dictated sentence.
    private var engine = AVAudioEngine()
    private let ioQueue = DispatchQueue(label: "UtteranceCapture.io", qos: .userInitiated)

    /// The tap path's state. Only touched on `ioQueue` — every access sits in
    /// an `ioQueue.sync`/`async` block or a function only called from one —
    /// which is what makes the unchecked Sendable true.
    private nonisolated final class IOState: @unchecked Sendable {
        var converter: AVAudioConverter?
        var pendingInputs: [AVAudioPCMBuffer] = []
        var samples: [Float] = []
        var voicedSinceDrain = false
        var lastVoicedSample: Int = 0     // index into samples
        var totalSamples: Int = 0
        // Diagnostics: how much the tap actually delivered.
        var tapCalls = 0
        var tapFrames = 0
        /// Rolling per-frame RMS history for the adaptive noise floor.
        var frameRMS: [Float] = []
        var noiseFloor: Float = 0
        // Meter coalescing (~12 Hz publishes).
        var meterRMS: Float = 0
        var meterPeak: Float = 0
        var lastMeterPublish: TimeInterval = 0
    }
    @ObservationIgnored private let io = IOState()
    private var startedAt: Date = .distantPast
    private var tick: Task<Void, Never>?
    /// Use Apple's voice-processing unit (echo cancellation, noise
    /// suppression, AGC) for the next session. Set by the controller from the
    /// dictation settings before `start()`. Costs ~1 s to bring up, so the
    /// raw path stays the default for an instant start.
    var voiceProcessing = false
    /// Whether the voice-processing unit currently exists on the engine.
    private var voiceProcessingActive = false
    private var configObserver: NSObjectProtocol?
    /// A route change mid-session that the capture could not survive:
    /// nothing more will arrive. What was buffered is still there for `stop()`.
    var onCaptureLost: (@MainActor () -> Void)?
    /// The audio route changed while idle; the engine's input node still
    /// describes the OLD device format, so the next tap would be refused.
    private var engineStale = false

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: UtteranceCapture.sampleRate,
        channels: 1, interleaved: false
    )!

    // MARK: - Voice activity

    /// Same conservative gate as the live captioner: real speech peaks far
    /// above room tone even when the smoothed RMS is quiet. `noiseFloor`
    /// (RMS of the quietest recent frames) raises the bar in a noisy room so
    /// steady fan/traffic noise never counts as speech.
    nonisolated static func isVoiced(rms: Float, peak: Float, noiseFloor: Float = 0) -> Bool {
        peak > max(0.02, noiseFloor * 6) && rms > max(0.0025, noiseFloor * 3)
    }

    /// Seconds of silence since the last voiced frame (0 while talking).
    var silenceSeconds: Double {
        ioQueue.sync {
            guard io.voicedSinceDrain else { return 0 }
            return Double(io.totalSamples - io.lastVoicedSample) / Self.sampleRate
        }
    }
    /// Whether anything voiced arrived since the last drain.
    var hasVoiceSinceDrain: Bool { ioQueue.sync { io.voicedSinceDrain } }
    var bufferedSeconds: Double { ioQueue.sync { Double(io.samples.count) / Self.sampleRate } }

    // MARK: - Lifecycle

    enum CaptureError: LocalizedError {
        case permission, noInput(String)
        /// The tap or the engine start failed: often a format change nobody
        /// announced, so `start()` retries once with a fresh engine.
        case engineStart(String)
        var errorDescription: String? {
            switch self {
            case .permission:
                return String(localized: "Microphone access denied. Grant it in System Settings → Privacy & Security → Microphone.")
            case .noInput(let r), .engineStart(let r):
                return r
            }
        }
    }

    /// Configure the input chain ahead of time. Enabling voice processing on
    /// a fresh engine takes seconds — measured 4 s on first use — which is
    /// exactly the moment the user starts talking. Called at launch and after
    /// every stop (when the mic is already authorized, so it never prompts).
    @MainActor
    func prewarm() {
        guard !isRunning, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        // Never hold a Bluetooth microphone open just to be ready. Opening
        // it drops the link to the hands-free profile — mono, 16 kHz, for
        // that device's PLAYBACK too — and it stays there as long as the
        // input is open, which for a prewarm means the whole session. The
        // user hears their soundbar go wrong and has no way to connect it to
        // an app they only left running. Same reason the voice-processing
        // unit is never kept warm, in a different costume.
        guard Self.captureDisturbsBluetooth() == false else {
            AppLog.info("dictation", "prewarm skipped — opening capture would drop a Bluetooth link to hands-free")
            return
        }
        let t0 = Date()
        do {
            try configureInput()
            try ExceptionTrap.run { self.engine.prepare() }
            AppLog.info("dictation", String(format: "capture prewarmed in %.2fs", Date().timeIntervalSince(t0)))
        } catch {
            AppLog.warn("dictation", "capture prewarm failed: \(error.localizedDescription)")
        }
    }

    /// Whether starting capture would put a Bluetooth link into hands-free
    /// mode — see `AudioInputDevices.captureWouldDisturbBluetooth`.
    static func captureDisturbsBluetooth() -> Bool {
        AudioInputDevices.captureWouldDisturbBluetooth(uid: RecorderSettings.inputDeviceUIDNow)
    }

    /// Grab the input node (raw — voice processing is handled by
    /// `setVoiceProcessing(_:)` at session boundaries only).
    @MainActor
    @discardableResult
    private func configureInput() throws -> AVAudioInputNode {
        // Chosen microphone FIRST — see `AudioInputDevices.apply`. Touching
        // `inputNode` before this opens whatever macOS calls the default
        // input, which is exactly what we are trying not to do.
        AudioInputDevices.apply(uid: RecorderSettings.inputDeviceUIDNow, to: engine)
        var grabbedInput: AVAudioInputNode?
        do {
            try ExceptionTrap.run { grabbedInput = self.engine.inputNode }
        } catch {
            throw CaptureError.noInput(String(localized: "Audio input unavailable: \(error.localizedDescription)"))
        }
        guard let input = grabbedInput else { throw CaptureError.noInput(String(localized: "No audio input device.")) }
        if configObserver == nil {
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleConfigurationChange() }
            }
        }
        return input
    }

    /// Create or destroy the voice-processing unit. The engine must be
    /// uninitialized for the toggle to be accepted (a prepared engine answers
    /// -10849), so the caller stops it first. Failures are logged, not
    /// swallowed — a silent failure here is exactly how an unwanted unit
    /// survives into idle time.
    @MainActor
    private func setVoiceProcessing(_ on: Bool, input: AVAudioInputNode) {
        guard voiceProcessingActive != on else { return }
        let t0 = Date()
        var toggleError: Error?
        try? ExceptionTrap.run {
            do { try input.setVoiceProcessingEnabled(on) } catch { toggleError = error }
        }
        if let toggleError {
            AppLog.warn("dictation", "voice processing \(on ? "enable" : "disable") failed: \(toggleError.localizedDescription)")
            voiceProcessingActive = input.isVoiceProcessingEnabled
            return
        }
        if on {
            // Duck other apps as little as macOS allows while we capture
            // (-4 dB instead of the default -15 dB).
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                enableAdvancedDucking: false, duckingLevel: .min
            )
        }
        voiceProcessingActive = on
        AppLog.info("dictation", String(format: "voice processing %@ in %.2fs",
                                        on ? "enabled" : "disabled", Date().timeIntervalSince(t0)))
    }

    /// The engine stops itself when the audio route changes (device
    /// switch, voice-processing graph rebuild). Mid-session, restart it so the
    /// tap keeps delivering instead of silently starving.
    @MainActor
    private func handleConfigurationChange() {
        guard isRunning else {
            // Idle — typically another app (a call) switching the mic's
            // sample rate. The prewarmed engine keeps the old format, and
            // every later press would fail with "Failed to create tap due to
            // format mismatch" until the app is restarted (seen: 44.1 kHz
            // after a meeting app took the mic). Rebuild on the next start.
            engineStale = true
            AppLog.info("dictation", "audio configuration changed while idle — engine will be rebuilt on next start")
            return
        }
        AppLog.warn("dictation", "audio configuration changed mid-session — rebuilding tap and restarting")
        // Restarting alone is not enough. The tap and the converter are
        // both built from the PREVIOUS native format; after a device switch
        // (headphones plugged in, mic changed, the voice-processing graph
        // rebuilding itself) a bare restart either throws on the format
        // mismatch (leaving the HUD saying LISTENING while nothing is
        // captured, and the whole utterance lost to "Nothing heard") or
        // resamples at the wrong ratio and produces garbage. Re-read the
        // format and rebuild both before starting.
        let input = engine.inputNode
        var nativeFormat: AVAudioFormat?
        do {
            try ExceptionTrap.run { nativeFormat = input.outputFormat(forBus: 0) }
        } catch {
            return lost("post-change format read failed: \(error.localizedDescription)")
        }
        guard let nativeFormat, nativeFormat.channelCount > 0, nativeFormat.sampleRate > 0,
              let monoFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32, sampleRate: nativeFormat.sampleRate,
                  channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: monoFormat, to: targetFormat)
        else {
            return lost("no usable input format after configuration change")
        }
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        // The old converter's filter tail goes out first, and old-route
        // buffers never reach the new converter: at the wrong rate they come
        // out at the wrong speed and pitch (see WavRecorder's route change).
        ioQueue.sync {
            flushConverterTail()
            io.pendingInputs.removeAll()
            io.converter = converter
        }
        do {
            try ExceptionTrap.run {
                let builtInMic = RawMicMode.builtInDevice(of: input)
                input.removeTap(onBus: 0)
                input.installTap(onBus: 0, bufferSize: 4096, format: nativeFormat) { @Sendable [weak self] buf, _ in
                    self?.ingest(buffer: buf, builtInMic: builtInMic)
                }
            }
        } catch {
            return lost("tap reinstall failed: \(error.localizedDescription)")
        }
        var startError: Error?
        try? ExceptionTrap.run {
            do { try self.engine.start() } catch { startError = error }
        }
        if let startError {
            lost("engine restart failed: \(startError.localizedDescription)")
        } else {
            AppLog.info("dictation", "capture resumed at \(Int(nativeFormat.sampleRate)) Hz, \(nativeFormat.channelCount) ch")
        }
    }

    @MainActor
    private func lost(_ reason: String) {
        AppLog.error("dictation", reason)
        onCaptureLost?()
    }

    @MainActor
    func start() async throws {
        guard !isRunning else { return }
        if engineStale {
            engineStale = false
            releaseEngine()
        }
        do {
            try await startOnce()
        } catch CaptureError.engineStart(let reason) {
            // A format change nobody announced (no configuration-change
            // notification reached us) looks exactly like this. A fresh
            // engine reads the device as it is now. Once — a second failure
            // is a real problem and goes to the user.
            AppLog.warn("dictation", "\(reason) — rebuilding the audio engine and retrying once")
            releaseEngine()
            try await startOnce()
        }
    }

    @MainActor
    private func startOnce() async throws {
        let t0 = Date()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw CaptureError.permission }
        default:
            throw CaptureError.permission
        }

        ioQueue.sync {
            io.samples.removeAll(keepingCapacity: true)
            io.pendingInputs.removeAll(keepingCapacity: true)
            io.voicedSinceDrain = false
            io.lastVoicedSample = 0
            io.totalSamples = 0
            io.tapCalls = 0
            io.tapFrames = 0
            io.frameRMS.removeAll(keepingCapacity: true)
            io.noiseFloor = 0
        }
        level = 0
        peakHistory = Array(repeating: 0, count: 48)
        elapsedSeconds = 0
        audioArrived = false

        let input = try configureInput()
        if voiceProcessing {
            // Uninitialize the prewarmed graph so the toggle is accepted.
            try? ExceptionTrap.run { self.engine.stop() }
            setVoiceProcessing(true, input: input)
        }
        // Without this defer every throw below would leave the
        // voice-processing unit alive. `stop()` is the only other place that
        // takes it down and it early-returns on `guard isRunning` — which is
        // set at the very end of this function — so a failed start (device
        // yanked, input held by another app, unreadable format) would leave
        // coreaudiod ducking every other app by 15 dB for the rest of the
        // app's life, with the controller only showing a message.
        var startedCleanly = false
        defer {
            if !startedCleanly {
                try? ExceptionTrap.run { self.engine.stop() }
                try? ExceptionTrap.run { input.removeTap(onBus: 0) }
                setVoiceProcessing(false, input: input)
            }
        }

        // Read the format AFTER the voice-processing decision: it changes.
        var nativeFormat: AVAudioFormat?
        do {
            try ExceptionTrap.run { nativeFormat = input.outputFormat(forBus: 0) }
        } catch {
            throw CaptureError.noInput(String(localized: "Couldn't read input format: \(error.localizedDescription)"))
        }
        guard let nativeFormat, nativeFormat.channelCount > 0, nativeFormat.sampleRate > 0 else {
            throw CaptureError.noInput(String(localized: "No microphone available (check System Settings → Privacy & Security → Microphone)."))
        }
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: nativeFormat.sampleRate,
            channels: 1, interleaved: false
        ), let converter = AVAudioConverter(from: monoFormat, to: targetFormat) else {
            throw CaptureError.noInput(String(localized: "Cannot build audio converter."))
        }
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        ioQueue.sync { io.converter = converter }

        do {
            try ExceptionTrap.run {
                let builtInMic = RawMicMode.builtInDevice(of: input)
                input.removeTap(onBus: 0)
                input.installTap(onBus: 0, bufferSize: 4096, format: nativeFormat) { @Sendable [weak self] buf, _ in
                    self?.ingest(buffer: buf, builtInMic: builtInMic)
                }
            }
        } catch {
            throw CaptureError.engineStart(String(localized: "Couldn't install audio tap: \(error.localizedDescription)"))
        }
        do {
            try ExceptionTrap.run { self.engine.prepare() }
            var startError: Error?
            try ExceptionTrap.run {
                do { try self.engine.start() } catch { startError = error }
            }
            if let startError { throw startError }
        } catch {
            try? ExceptionTrap.run { input.removeTap(onBus: 0) }
            ioQueue.sync { io.converter = nil }
            throw CaptureError.engineStart(String(localized: "Audio engine failed to start: \(error.localizedDescription)"))
        }

        startedAt = Date()
        isRunning = true
        startedCleanly = true
        tick = Task { @MainActor [weak self] in
            while let self, self.isRunning {
                self.elapsedSeconds = Date().timeIntervalSince(self.startedAt)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        AppLog.info("dictation", String(format: "capture started in %.2fs (%d Hz, %d ch)",
                                        Date().timeIntervalSince(t0), Int(nativeFormat.sampleRate),
                                        Int(nativeFormat.channelCount)))
    }

    /// Stop the engine and return everything captured since the last drain.
    @MainActor
    @discardableResult
    func stop() -> [Float] {
        guard isRunning else { return [] }
        isRunning = false
        audioArrived = false
        tick?.cancel()
        tick = nil
        // The hold watchdog of the next session reads this before its own
        // start resets it: a 180 s leftover would end that session at once.
        elapsedSeconds = 0
        let wasRunning = engine.isRunning
        try? ExceptionTrap.run {
            self.engine.stop()
            self.engine.inputNode.removeTap(onBus: 0)
        }
        let (out, calls, frames): ([Float], Int, Int) = ioQueue.sync {
            flushConverterTail()
            let s = io.samples
            io.samples.removeAll()
            io.pendingInputs.removeAll()
            io.converter = nil
            io.voicedSinceDrain = false
            return (s, io.tapCalls, io.tapFrames)
        }
        level = 0
        AppLog.info("dictation", String(format: "capture stopped: %.2fs (tap %d calls, %d frames, engine %@)",
                                        Double(out.count) / Self.sampleRate, calls, frames,
                                        wasRunning ? "running" : "stopped"))
        // Tear the voice-processing unit down so other apps get their
        // volume back, then keep the raw graph warm for the next passage —
        // except on Bluetooth, where staying warm means the link never climbs
        // back out of hands-free mode after a single dictated sentence.
        if voiceProcessingActive, let input = try? configureInput() {
            setVoiceProcessing(false, input: input)
        }
        if Self.captureDisturbsBluetooth() {
            AppLog.info("dictation", "releasing the Bluetooth input — rebuilding the engine instead of keeping it warm")
            releaseEngine()
        } else {
            try? ExceptionTrap.run { self.engine.prepare() }
        }
        return out
    }

    /// Drop the engine and build a fresh one, which is the only way to make
    /// the input device close: `stop()` leaves it open, `reset()` leaves it
    /// open, and there is no API to disable an input node that has been used.
    /// Costs the next session a cold start (~0.15 s for the raw graph), which
    /// is the right trade against holding someone's headphones in hands-free
    /// mode indefinitely.
    @MainActor
    private func releaseEngine() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        try? ExceptionTrap.run { self.engine.stop() }
        engine = AVAudioEngine()
        // The flag describes the OLD input node. A fresh engine's node has no
        // voice-processing unit, so leaving it true would make the `guard` in
        // `setVoiceProcessing` swallow every later enable — "MIC · FILTERED"
        // silently off for the rest of the session, with nothing in the log.
        voiceProcessingActive = false
    }

    /// Copy of the audio buffered so far (live preview) — nothing is consumed.
    func snapshot() -> [Float] {
        ioQueue.sync { io.samples }
    }

    /// Take the buffered audio (for a pause flush) and keep capturing.
    func drain() -> [Float] {
        ioQueue.sync {
            let s = io.samples
            io.samples.removeAll(keepingCapacity: true)
            io.voicedSinceDrain = false
            return s
        }
    }

    // MARK: - Ingest (tap thread → ioQueue)

    nonisolated private func ingest(buffer: AVAudioPCMBuffer, builtInMic: AudioDeviceID?) {
        guard buffer.frameLength > 0, let mono = WavRecorder.downmixToMono(buffer, rawArray: builtInMic.map(RawMicMode.isRawNow) ?? false) else { return }
        ioQueue.async { [weak self] in self?.enqueueAndDrain(mono) }
    }

    nonisolated private func enqueueAndDrain(_ input: AVAudioPCMBuffer) {
        let io = self.io
        io.tapCalls += 1
        io.tapFrames += Int(input.frameLength)
        if io.tapCalls == 1 {
            Task { @MainActor [weak self] in self?.markAudioArrived() }
        }
        guard let converter = io.converter else { return }
        // A tap buffer from before a route change, still queued here.
        let rate = converter.inputFormat.sampleRate
        guard abs(input.format.sampleRate - rate) < 0.5 else { return }
        io.pendingInputs.append(input)
        let ratio = targetFormat.sampleRate / input.format.sampleRate
        while true {
            let cap = AVAudioFrameCount(Double(input.frameLength) * ratio + 256)
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(1024, cap)) else { return }
            var error: NSError?
            // Called synchronously inside `convert`, so still on ioQueue.
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                guard !io.pendingInputs.isEmpty else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                outStatus.pointee = .haveData
                return io.pendingInputs.removeFirst()
            }
            if status == .error { return }
            let n = Int(outBuf.frameLength)
            guard n > 0, let ptr = outBuf.floatChannelData?[0] else { break }
            append(Array(UnsafeBufferPointer(start: ptr, count: n)))
            if io.pendingInputs.isEmpty && status == .inputRanDry { break }
        }
    }

    @MainActor
    private func markAudioArrived() {
        guard isRunning, !audioArrived else { return }
        audioArrived = true
        AppLog.info("dictation", String(format: "first audio %.2fs after engine start",
                                        Date().timeIntervalSince(startedAt)))
        onAudioArrived?()
    }

    nonisolated private func flushConverterTail() {
        guard let converter = io.converter,
              let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 8192) else { return }
        var error: NSError?
        _ = converter.convert(to: outBuf, error: &error) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        let n = Int(outBuf.frameLength)
        guard n > 0, let ptr = outBuf.floatChannelData?[0] else { return }
        append(Array(UnsafeBufferPointer(start: ptr, count: n)))
    }

    /// Runs on ioQueue. Appends, updates the voice-activity clock, and
    /// publishes the meter at ~12 Hz.
    nonisolated private func append(_ chunk: [Float]) {
        let io = self.io
        io.samples.append(contentsOf: chunk)
        io.totalSamples += chunk.count
        var sumSq: Float = 0
        var peak: Float = 0
        for s in chunk {
            sumSq += s * s
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
        }
        let rms = (sumSq / Float(max(1, chunk.count))).squareRoot()
        // Adaptive floor: the 20th percentile of the last ~4 s of frames.
        io.frameRMS.append(rms)
        if io.frameRMS.count > 200 { io.frameRMS.removeFirst(io.frameRMS.count - 200) }
        if io.frameRMS.count >= 20 {
            let sorted = io.frameRMS.sorted()
            io.noiseFloor = sorted[sorted.count / 5]
        }
        if Self.isVoiced(rms: rms, peak: peak, noiseFloor: io.noiseFloor) {
            io.voicedSinceDrain = true
            io.lastVoicedSample = io.totalSamples
        }
        io.meterRMS = max(io.meterRMS, rms)
        io.meterPeak = max(io.meterPeak, peak)
        let now = Date().timeIntervalSince1970
        if now - io.lastMeterPublish >= 0.08 {
            io.lastMeterPublish = now
            let r = io.meterRMS, p = io.meterPeak
            io.meterRMS = 0; io.meterPeak = 0
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.level = max(r, self.level * 0.85)
                var hist = self.peakHistory
                hist.removeFirst()
                hist.append(p)
                self.peakHistory = hist
            }
        }
    }

    // MARK: - Gain

    /// Mic sensitivity from Settings → Audio Input, applied to the utterance
    /// before recognition. AUTO peak-normalizes a quiet take to −3 dBFS;
    /// fixed steps multiply and clip.
    nonisolated static func applyGain(_ samples: [Float], sensitivity: RecorderSettings.MicSensitivity) -> [Float] {
        guard !samples.isEmpty else { return samples }
        var peak: Float = 0
        for s in samples { let a = s < 0 ? -s : s; if a > peak { peak = a } }
        guard peak > 0 else { return samples }
        let gain: Float
        if let fixed = sensitivity.fixedGain {
            gain = fixed
        } else {
            // Only boost quiet audio; never attenuate a healthy signal.
            // Cap at +24 dB so a near-silent take doesn't become noise.
            guard peak < 0.25 else { return samples }
            gain = min(16, 0.7 / peak)
        }
        return samples.map { max(-1, min(1, $0 * gain)) }
    }
}

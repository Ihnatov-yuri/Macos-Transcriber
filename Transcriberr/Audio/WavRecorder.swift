import Foundation
@preconcurrency import AVFoundation
import Observation
import Synchronization

/// Records from the default input device, converts to 16 kHz mono Float32 PCM,
/// writes a standards-compliant WAV file, and publishes one-second chunk
/// events for the live-transcription path.
///
/// All I/O happens on a private serial queue so AVAudioFile writes stay
/// in-order: the tap path's state lives in `io` and is only touched there.
/// Only `level` / `elapsedMs` / `state` are mutated on MainActor.
/// Not `@MainActor`, for the same reason as `AppContainer`:
/// `_SwiftData_SwiftUI` blows up on actor-isolated @Observable types
/// in macOS 26.5. Mutations happen on MainActor in practice (Tasks hop
/// into MainActor before writing), but the class declaration must stay
/// actor-free — explicitly `nonisolated`, since the module default is the
/// main actor.
@Observable
nonisolated final class WavRecorder: @unchecked Sendable {
    struct Chunk: Sendable {
        let samples: [Float]
        let startTimeSeconds: Double
    }

    enum State: Equatable {
        case idle
        case recording(file: URL)
        case paused(file: URL)
        case failed(reason: String)
        case saved(file: URL, durationSeconds: Double)
    }

    // MARK: - Observable state

    private(set) var state: State = .idle
    private(set) var level: Float = 0           // 0..1 RMS
    private(set) var elapsedMs: Int64 = 0

    /// Rolling per-tap peak history for the live waveform (newest at end).
    /// 64 buckets so the Record screen can draw an Android-style bar history.
    private(set) var peakHistory: [Float] = Array(repeating: 0, count: 64)

    nonisolated static let sampleRate: Double = 16_000
    /// Live-caption feed granularity. One second: the
    /// live worker finds phrase ends in the audio itself and needs it fresh.
    nonisolated static let chunkSeconds: Double = 1

    // MARK: - Internals

    private let engine = AVAudioEngine()

    /// Audio I/O happens off main. `audioFile` and the chunk buffer live here.
    private let ioQueue = DispatchQueue(label: "WavRecorder.io", qos: .userInitiated)

    /// The tap path's state. Only touched on `ioQueue` — every access below
    /// sits in an `ioQueue.sync`/`async` block or a function only called from
    /// one — which is what makes the unchecked Sendable true.
    private nonisolated final class IOState: @unchecked Sendable {
        var converter: AVAudioConverter?
        var audioFile: AVAudioFile?
        var chunkBuffer: [Float] = []
        var totalSamplesWritten: Int = 0
        var inputFormat: AVAudioFormat?
        var writeFailed = false
        /// Pending native-rate input buffers waiting to be resampled. The
        /// converter pulls from here; we return `.noDataNow` when it's empty
        /// so the converter keeps its filter state ALIVE across taps
        /// (continuous streaming resample).
        var pendingInputs: [AVAudioPCMBuffer] = []
    }
    @ObservationIgnored private let io = IOState()

    private let targetFormat: AVAudioFormat = {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: WavRecorder.sampleRate,
            channels: 1,
            interleaved: false
        )!
    }()

    private var sessionStart: Date = .distantPast
    private var pausedAccumulatedMs: Int64 = 0
    private var pauseBeganAt: Date?
    /// The elapsed-time ticker. Held so resume() can restart it: the loop
    /// exits the moment state leaves `.recording` (pause), and without a
    /// restart the on-screen timer (and the duration saved from it) would
    /// freeze at the pause point for the rest of the session.
    private var tickTask: Task<Void, Never>?

    /// Live-caption feed: one stream per subscriber (see `LiveChunkFeed`).
    let liveFeed = LiveChunkFeed(backlog: WavRecorder.liveChunkBacklog)

    init() {}

    /// Live captions consume these one-second chunks in real time; if the
    /// consumer falls behind (a stalled main thread), an unbounded stream
    /// grows for the whole session and the captions fall further and further
    /// behind the audio. Dropping the oldest backlog keeps captions near the
    /// live edge — the transcript of record comes from the file, not from
    /// this feed. The live worker only appends on arrival, so 40 s of slack
    /// is never reached in normal use.
    static let liveChunkBacklog = 40


    // MARK: - Public API

    /// Claimed and released on the cooperative pool (`start()` is
    /// `@concurrent`) and read on main by `isCapturing`: a plain Bool would race.
    private let starting = Mutex(false)

    /// A capture is starting or has a file open. Launch-time crash repair
    /// (`WavRepair`) must not run while this is true.
    var isCapturing: Bool { starting.withLock { $0 } || openFileURL != nil }

    /// Capture cannot carry on (the mic went away and no restart worked).
    /// What was recorded is still saved by `stop()`.
    @ObservationIgnored @MainActor var onFailed: ((String) -> Void)?
    /// The first failed write of a session: usually a full disk.
    @ObservationIgnored @MainActor var onWriteFailed: ((String) -> Void)?

    static var writeFailedMessage: String {
        String(localized: "The audio can no longer be written to disk. Free some space: what was recorded so far is kept.")
    }

    /// Nonisolated on purpose: voice-processing setup and `engine.start()`
    /// block for up to seconds and must not sit on the main thread. The
    /// price is that this body runs on the cooperative pool — so every
    /// field SwiftUI observes (`state`, `level`, `peakHistory`) and every
    /// field the main-actor ticker reads (`sessionStart`,
    /// `pausedAccumulatedMs`) is written through a MainActor hop. Writing
    /// them straight from the pool races the meter and ticker tasks that
    /// write the same fields on the main actor.
    /// `@concurrent` keeps it there: a plain nonisolated async function
    /// runs on its caller's actor, which for the Record button is main.
    @concurrent
    func start() async throws {
        let alreadyRecording = await MainActor.run { () -> Bool in
            // Paused too: a second file would replace the open one.
            switch state {
            case .recording, .paused: return true
            default: return false
            }
        }
        if alreadyRecording { return }
        // Double-tap raced past the state check: one claim wins.
        guard starting.withLock({ s in defer { s = true }; return !s }) else { return }
        defer { starting.withLock { $0 = false } }

        // ── Permission gate. AVAudioEngine.prepare() throws an NSException
        //    when mic access hasn't been granted yet; that NSException kills
        //    the app with SIGABRT (it's not catchable from Swift `try`).
        //    Resolve TCC up front so the engine call always sees a granted
        //    status (or we bail cleanly).
        //
        //    IMPORTANT: only call `requestAccess` when the status is genuinely
        //    undetermined. Calling it spins up the AVCapture subsystem whose
        //    async continuation can hang on macOS even when permission was
        //    already granted, which leaves the record button "stuck" (start()
        //    never returns, so uiState stays .idle). When already authorized
        //    we skip straight to the engine setup.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                await setState(.failed(reason: String(localized: "Microphone access denied. Grant it in System Settings → Privacy & Security → Microphone, then try again.")))
                AppLog.error("recorder", "microphone permission denied")
                throw RecorderError.noInput
            }
        case .denied, .restricted:
            await setState(.failed(reason: String(localized: "Microphone access denied. Grant it in System Settings → Privacy & Security → Microphone, then try again.")))
            AppLog.error("recorder", "microphone permission denied/restricted")
            throw RecorderError.noInput
        @unknown default:
            break
        }

        // Reset
        await MainActor.run {
            sessionStart = Date()
            pausedAccumulatedMs = 0
            pauseBeganAt = nil
            level = 0
            peakHistory = Array(repeating: 0, count: 64)
        }
        ioQueue.sync {
            io.chunkBuffer.removeAll(keepingCapacity: true)
            io.pendingInputs.removeAll(keepingCapacity: true)
            io.totalSamplesWritten = 0
            io.writeFailed = false
        }

        // ── Engine + tap. Every AVAudioEngine touch below is wrapped in
        //    ExceptionTrap so any NSException becomes a Swift Error we can
        //    surface in the UI instead of crashing.
        //
        //    ORDER MATTERS: AVAudioEngine instantiates its input node lazily,
        //    on first access of `engine.inputNode`. Calling `prepare()` (or
        //    `start()`) before that access trips the assertion
        //      "required condition is false: inputNode != nullptr || outputNode != nullptr"
        //    an NSException that kills recording. So we grab
        //    `inputNode` FIRST, install the tap, and only then prepare/start.

        // Some macOS versions throw on `engine.inputNode` itself when no
        // input device is available. Trap that too.
        // Honour the microphone chosen in Settings → Audio Input. Must land
        // BEFORE `engine.inputNode` — see `AudioInputDevices.apply`; touching
        // the input node first opens the system default whatever we ask for
        // afterwards.
        AudioInputDevices.apply(uid: RecorderSettings.inputDeviceUIDNow, to: engine)
        var grabbedInput: AVAudioInputNode?
        do {
            try ExceptionTrap.run { grabbedInput = self.engine.inputNode }
        } catch {
            await setState(.failed(reason: String(localized: "Audio input unavailable: \(error.localizedDescription)")))
            AppLog.error("recorder", "engine.inputNode threw: \(error.localizedDescription)")
            throw RecorderError.noInput
        }
        guard let input = grabbedInput else {
            await setState(.failed(reason: String(localized: "No audio input device.")))
            throw RecorderError.noInput
        }

        // Apple voice processing on the input node = same DSP FaceTime uses:
        // echo cancellation + spectral noise suppression + AGC. Free and
        // dramatically cleaner than raw mic. Must be enabled BEFORE the
        // engine starts; after enabling, the input format may change so we
        // read it again below. Also throws NSException on some configs.
        //
        // While the unit exists, coreaudiod ducks every other app's output
        // (15 dB by default). It is disabled again in `stop()` — leaving it
        // alive between recordings keeps the whole Mac quiet — and capped at
        // the mildest ducking level macOS offers (-4 dB) while recording.
        // Without the defer below, every `throw` after this point would leave
        // the voice-processing unit alive on the input node, and `stop()`
        // (the only other place that disables it) is never reached by a
        // failed start. Every other app on the Mac would stay ducked by 15 dB
        // for the rest of the session, with no way back short of quitting,
        // after any start failure (device busy, mic unplugged between
        // resolve and start, bad format).
        var startedCleanly = false
        defer {
            if !startedCleanly { releaseVoiceProcessing() }
        }

        if RecorderSettings.noiseSuppressionNow {
            let t0 = Date()
            var toggleError: Error?
            do {
                try ExceptionTrap.run {
                    do { try input.setVoiceProcessingEnabled(true) } catch { toggleError = error }
                }
            } catch {
                toggleError = error
            }
            if let toggleError {
                AppLog.warn("recorder", "voice processing rejected: \(toggleError.localizedDescription)")
            } else {
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                    enableAdvancedDucking: false, duckingLevel: .min
                )
                AppLog.info("recorder", String(format: "voice processing enabled in %.2fs", Date().timeIntervalSince(t0)))
            }
        } else {
            try? ExceptionTrap.run {
                try? input.setVoiceProcessingEnabled(false)
            }
        }

        var nativeFormat: AVAudioFormat?
        do {
            try ExceptionTrap.run {
                nativeFormat = input.outputFormat(forBus: 0)
            }
        } catch {
            await setState(.failed(reason: String(localized: "Couldn't read input format: \(error.localizedDescription)")))
            AppLog.error("recorder", "outputFormat threw: \(error.localizedDescription)")
            throw RecorderError.noInput
        }
        guard let nativeFormat else {
            await setState(.failed(reason: String(localized: "Input format unavailable.")))
            throw RecorderError.noInput
        }
        guard nativeFormat.channelCount > 0, nativeFormat.sampleRate > 0 else {
            await setState(.failed(reason: String(localized: "No microphone available (check System Settings → Privacy & Security → Microphone).")))
            AppLog.error("recorder", "input has no channels: channelCount=\(nativeFormat.channelCount) sampleRate=\(nativeFormat.sampleRate)")
            throw RecorderError.noInput
        }
        AppLog.info("recorder", "input format: \(nativeFormat.sampleRate) Hz, \(nativeFormat.channelCount) ch, common=\(nativeFormat.commonFormat.rawValue)")

        // Build the converter from a MONO version of the native rate, NOT the
        // raw multichannel format. AVAudioConverter's automatic N→1 downmix
        // produces pure silence for many multichannel/aggregate inputs (e.g.
        // the 9-channel "wide-range" device) because it maps no source channel
        // to the mono destination. We downmix to mono ourselves in `ingest`
        // (see downmixToMono) and hand the converter clean mono → 16 kHz.
        guard let nativeMonoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: nativeFormat.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            await setState(.failed(reason: String(localized: "Cannot build mono input format.")))
            throw RecorderError.noInput
        }
        guard let converter = AVAudioConverter(from: nativeMonoFormat, to: targetFormat) else {
            await setState(.failed(reason: String(localized: "Cannot build audio converter.")))
            throw RecorderError.noInput
        }
        // Normal (not Mastering): Mastering is an offline algorithm with huge
        // priming latency — fed one tap buffer at a time it emits almost
        // nothing. Normal is the streaming-friendly resampler and produces
        // output proportional to each buffer.
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        let url = makeOutputURL()
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forWriting: url, settings: targetFormat.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            let reason = String(localized: "Cannot open output file (\(error.localizedDescription)). Try recording again.")
            await setState(.failed(reason: reason))
            AppLog.error("recorder", "AVAudioFile.init failed: \(error.localizedDescription)")
            throw RecorderError.io(reason)
        }

        ioQueue.sync {
            io.converter = converter
            io.audioFile = file
            io.inputFormat = nativeFormat
        }

        // installTap can also throw NSException on a bad format match.
        do {
            try ExceptionTrap.run {
                let builtInMic = RawMicMode.builtInDevice(of: input)
                input.removeTap(onBus: 0)
                input.installTap(onBus: 0, bufferSize: 4096, format: nativeFormat) { @Sendable [weak self] buf, _ in
                    self?.ingest(buffer: buf, builtInMic: builtInMic)
                }
            }
        } catch {
            discardPartialFile(url)
            await setState(.failed(reason: String(localized: "Couldn't install audio tap: \(error.localizedDescription)")))
            AppLog.error("recorder", "installTap threw: \(error.localizedDescription)")
            throw RecorderError.noInput
        }

        // Now that the input node exists and the tap is installed, prepare()
        // has a node graph to validate and won't trip the inputNode != nullptr
        // assertion. (Harmless if start() would do it implicitly — it just
        // pre-allocates resources.)
        do {
            try ExceptionTrap.run { self.engine.prepare() }
        } catch {
            try? ExceptionTrap.run { input.removeTap(onBus: 0) }
            discardPartialFile(url)
            await setState(.failed(reason: String(localized: "Audio engine failed to prepare: \(error.localizedDescription)")))
            AppLog.error("recorder", "engine.prepare threw: \(error.localizedDescription)")
            throw RecorderError.noInput
        }

        // engine.start() throws Swift errors most of the time, but also has
        // an NSException path on macOS 26.5 when voice processing fails to
        // activate. Trap both.
        var startError: Error?
        do {
            try ExceptionTrap.run {
                do {
                    try self.engine.start()
                } catch {
                    startError = error
                }
            }
        } catch {
            startError = error
        }
        if let startError {
            try? ExceptionTrap.run { input.removeTap(onBus: 0) }
            discardPartialFile(url)
            await setState(.failed(reason: String(localized: "AVAudioEngine.start failed: \(startError.localizedDescription)")))
            AppLog.error("recorder", "engine.start failed: \(startError.localizedDescription)")
            throw startError
        }

        AppLog.info("recorder", "started → \(url.path)")
        startedCleanly = true
        await MainActor.run {
            openFileURL = url
            state = .recording(file: url)
            startTickTask()
            observeConfigurationChanges()
        }
    }

    /// A start that fails after the output file is open must not leave it
    /// behind: `openFileURL` is only set on success, so no row and no Stop
    /// ever references it — a header-only Recording_*.wav in the library
    /// folder per failed start, forever. Closes the file on ioQueue first
    /// (a tap buffer already queued then finds no file) and deletes it; same
    /// cleanup MeetingRecorder's `startCapture` does for its three files.
    private func discardPartialFile(_ url: URL) {
        ioQueue.sync {
            io.audioFile = nil
            io.converter = nil
        }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Device changes

    @ObservationIgnored @MainActor private var configObserver: NSObjectProtocol?

    @MainActor
    private func observeConfigurationChanges() {
        guard configObserver == nil else { return }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleConfigurationChange() }
        }
    }

    /// The engine stops itself when the route changes (headphones plugged in,
    /// AirPods connecting, a new default input). Unhandled, the screen would
    /// keep saying RECORDING with a running clock while the file receives
    /// nothing, found out only at Stop. Same rebuild as `UtteranceCapture`:
    /// the tap and the converter were built from the previous native format.
    @MainActor
    private func handleConfigurationChange() {
        let wasPaused: Bool
        switch state {
        case .recording: wasPaused = false
        case .paused: wasPaused = true
        default: return
        }
        guard !engine.isRunning || wasPaused else { return }
        AppLog.warn("recorder", "audio configuration changed mid-recording — rebuilding tap and restarting")

        func fail(_ reason: String) {
            AppLog.error("recorder", reason)
            // Stop still salvages the file from a failed state (`openFileURL`).
            let message = String(localized: "The microphone changed and recording could not continue (\(reason)). Press Stop to keep what was recorded.")
            state = .failed(reason: message)
            // The Record screen stops and saves by itself on this.
            onFailed?(String(localized: "The microphone changed and recording could not continue (\(reason)). What was recorded is in the Library."))
        }

        let input = engine.inputNode
        var nativeFormat: AVAudioFormat?
        try? ExceptionTrap.run { nativeFormat = input.outputFormat(forBus: 0) }
        guard let nativeFormat, nativeFormat.channelCount > 0, nativeFormat.sampleRate > 0,
              let monoFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32, sampleRate: nativeFormat.sampleRate,
                  channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: monoFormat, to: targetFormat)
        else { return fail("no usable input after the change") }
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        ioQueue.sync {
            // Whatever the old converter still holds belongs in the file
            // before the rate changes underneath it.
            self.flushConverterTail()
            io.pendingInputs.removeAll()
            io.converter = converter
            io.inputFormat = nativeFormat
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
            return fail("tap reinstall failed: \(error.localizedDescription)")
        }
        guard !wasPaused else { return }   // resume() starts the engine
        var startError: Error?
        do {
            try ExceptionTrap.run {
                do { try self.engine.start() } catch { startError = error }
            }
        } catch {
            startError = error
        }
        if let startError { return fail("engine restart failed: \(startError.localizedDescription)") }
        AppLog.info("recorder", "capture resumed at \(Int(nativeFormat.sampleRate)) Hz, \(nativeFormat.channelCount) ch")
    }

    /// Observable writes from the nonisolated `start()`/`stop()` paths.
    private func setState(_ new: State) async {
        await MainActor.run { state = new }
    }

    @MainActor
    func pause() {
        guard case let .recording(file) = state else { return }
        // Wrapped: engine.pause() can raise an NSException (uncatchable by
        // Swift try) on macOS 26.5 — that would SIGABRT the whole app.
        try? ExceptionTrap.run { self.engine.pause() }
        pauseBeganAt = Date()
        state = .paused(file: file)
    }

    @MainActor
    func resume() {
        guard case let .paused(file) = state else { return }
        if let begin = pauseBeganAt {
            pausedAccumulatedMs += Int64(Date().timeIntervalSince(begin) * 1000)
        }
        pauseBeganAt = nil
        var startError: Error?
        do {
            try ExceptionTrap.run {
                do { try self.engine.start() } catch { startError = error }
            }
        } catch {
            startError = error
        }
        if let startError {
            state = .failed(reason: String(localized: "Resume failed: \(startError.localizedDescription)"))
            onFailed?(String(localized: "Resume failed: \(startError.localizedDescription). What was recorded is in the Library."))
        } else {
            state = .recording(file: file)
            // The ticker stopped itself on pause — bring it back.
            startTickTask()
        }
    }

    /// The file the current session is writing, kept outside `state` so a
    /// `.failed` transition can't lose track of audio already on disk.
    private var openFileURL: URL?

    /// `@concurrent` for the same reason as `start()`: engine.stop() and the
    /// voice-processing release block.
    @discardableResult
    @concurrent
    func stop() async throws -> URL? {
        let session: URL? = await MainActor.run {
            switch state {
            case .recording(let u), .paused(let u):
                return u
            case .failed:
                // A failed RESUME (mic unplugged while paused) leaves the UI
                // still showing RECORDING. Returning here before the engine
                // stop, the tap removal, the file close and the voice
                // processing release would leave the mic open and the duck
                // on, and silently throw away everything already recorded.
                guard let open = openFileURL else { return nil }
                AppLog.warn("recorder", "stopping after a failed state — salvaging \(open.lastPathComponent)")
                return open
            default:
                return nil
            }
        }
        guard let url = session else { return nil }

        // Wrapped: engine.stop() and inputNode.removeTap can both raise
        // NSExceptions on macOS 26.5 — SIGABRT risk on every Stop press.
        try? ExceptionTrap.run {
            self.engine.stop()
            self.engine.inputNode.removeTap(onBus: 0)
        }

        // Final flush — drain the converter's internal tail (filter delay),
        // make sure pending I/O has settled, then close the file.
        let written: Int = await withCheckedContinuation { cont in
            ioQueue.async {
                self.flushConverterTail()
                let io = self.io
                let w = io.totalSamplesWritten
                io.pendingInputs.removeAll()
                io.audioFile = nil
                io.converter = nil
                cont.resume(returning: w)
            }
        }
        let duration = Double(written) / Self.sampleRate
        releaseVoiceProcessing()
        AppLog.info("recorder", "stopped: \(written) samples (\(String(format: "%.2f", duration))s) → \(url.path)")
        await MainActor.run {
            liveFeed.finishAll()
            openFileURL = nil
            state = .saved(file: url, durationSeconds: duration)
        }
        return url
    }

    /// Destroy the voice-processing unit once capture is over so coreaudiod
    /// lifts its duck on other apps. `engine.stop()` alone does not — only
    /// the toggle does (measured: `unducking device` follows the disable).
    /// The engine is stopped (uninitialized) by then, so the toggle is
    /// accepted; it is re-enabled by the next `start()`.
    private func releaseVoiceProcessing() {
        var wasOn = false
        var toggleError: Error?
        try? ExceptionTrap.run {
            let input = self.engine.inputNode
            guard input.isVoiceProcessingEnabled else { return }
            wasOn = true
            do { try input.setVoiceProcessingEnabled(false) } catch { toggleError = error }
        }
        guard wasOn else { return }
        if let toggleError {
            AppLog.warn("recorder", "voice processing release failed: \(toggleError.localizedDescription)")
        } else {
            AppLog.info("recorder", "voice processing released")
        }
    }

    // MARK: - Tap-thread ingestion
    //
    // Runs on AVAudioEngine's internal queue. We hop into our own serial
    // ioQueue immediately to keep AVAudioFile writes ordered.

    nonisolated private func ingest(buffer: AVAudioPCMBuffer, builtInMic: AudioDeviceID?) {
        guard buffer.frameLength > 0 else { return }
        // Downmix N channels → mono here on the tap thread (also produces a
        // buffer we OWN, so it's safe to hold across the async hop — the tap
        // buffer itself is recycled the instant this callback returns).
        guard let mono = Self.downmixToMono(buffer, rawArray: builtInMic.map(RawMicMode.isRawNow) ?? false) else { return }
        ioQueue.async { [weak self] in
            self?.enqueueAndDrain(mono)
        }
    }

    /// Collapse a multichannel capture buffer to a single mono buffer at the
    /// same sample rate. AVAudioConverter can't be trusted to do N→1 (it
    /// silently outputs zeros on many multichannel inputs), so we mix by hand:
    /// average only the channels carrying signal in this buffer, so a lone
    /// live mic on a 9-channel device isn't attenuated by 8 silent channels.
    /// `rawArray`: the built-in mic while a call app has it in its raw mode,
    /// whose level needs restoring (see `RawMicMode`).
    nonisolated static func downmixToMono(_ buffer: AVAudioPCMBuffer, rawArray: Bool = false) -> AVAudioPCMBuffer? {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, let data = buffer.floatChannelData else { return nil }
        guard let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: buffer.format.sampleRate,
                                          channels: 1, interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFmt,
                                          frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        mono.frameLength = AVAudioFrameCount(frames)
        let out = mono.floatChannelData![0]

        func finished() -> AVAudioPCMBuffer {
            if rawArray {
                RawMicMode.restoreLive(UnsafeMutableBufferPointer(start: out, count: frames),
                                       sampleRate: buffer.format.sampleRate)
            }
            return mono
        }
        if channels == 1 {
            memcpy(out, data[0], frames * MemoryLayout<Float>.size)
            return finished()
        }

        // Find channels with actual energy (sparse scan for speed).
        var activeChannels: [Int] = []
        for c in 0 ..< channels {
            var energy: Float = 0
            var i = 0
            while i < frames { energy += data[c][i] * data[c][i]; i += 16 }
            if energy > 1e-9 { activeChannels.append(c) }
        }
        let mix = activeChannels.isEmpty ? Array(0 ..< channels) : activeChannels
        let inv = 1.0 / Float(mix.count)
        for i in 0 ..< frames {
            var acc: Float = 0
            for c in mix { acc += data[c][i] }
            out[i] = acc * inv
        }
        return finished()
    }

    /// Append the freshly-captured buffer and pull everything the converter
    /// can now produce. ONE long-lived converter, no reset, no per-buffer
    /// endOfStream — that's what keeps the resampler's filter continuous and
    /// the output free of per-buffer priming/flush artifacts.
    nonisolated private func enqueueAndDrain(_ input: AVAudioPCMBuffer) {
        let io = self.io
        guard let converter = io.converter, let audioFile = io.audioFile else { return }
        // A route change swaps the converter for one at the new rate, but
        // tap buffers from the old route can still be queued behind it on
        // ioQueue: fed to the new converter they come out at the wrong
        // speed and pitch. Those few milliseconds are dropped instead.
        let rate = converter.inputFormat.sampleRate
        if !io.pendingInputs.isEmpty {
            io.pendingInputs = Self.buffers(io.pendingInputs, matchingRate: rate)
        }
        guard Self.buffers([input], matchingRate: rate).count == 1 else {
            AppLog.warn("recorder", "dropping a \(Int(input.format.sampleRate)) Hz buffer queued before the input changed to \(Int(rate)) Hz")
            return
        }
        io.pendingInputs.append(input)

        let ratio = targetFormat.sampleRate / input.format.sampleRate
        while true {
            let outCapacity = AVAudioFrameCount(Double(input.frameLength) * ratio + 256)
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(1024, outCapacity))
            else { return }

            var error: NSError?
            // Called synchronously inside `convert`, so still on ioQueue.
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                guard !io.pendingInputs.isEmpty else {
                    // Nothing buffered right now — DON'T end the stream, just
                    // pause. The converter retains its state for the next tap.
                    outStatus.pointee = .noDataNow
                    return nil
                }
                outStatus.pointee = .haveData
                return io.pendingInputs.removeFirst()
            }

            if status == .error {
                AppLog.warn("recorder", "convert error: \(error?.localizedDescription ?? "unknown")")
                return
            }
            let outFrames = Int(outBuf.frameLength)
            guard outFrames > 0, let ptr = outBuf.floatChannelData?[0] else { break }

            do {
                try audioFile.write(from: outBuf)
            } catch {
                if !io.writeFailed {
                    io.writeFailed = true
                    AppLog.error("recorder", "audioFile.write failed: \(error.localizedDescription)")
                    Task { @MainActor [weak self] in self?.onWriteFailed?(Self.writeFailedMessage) }
                }
                return
            }

            let samples = Array(UnsafeBufferPointer(start: ptr, count: outFrames))
            io.totalSamplesWritten += outFrames
            self.appendToChunkBuffer(samples)

            let rms = WavRecorder.rms(samples)
            let peak = WavRecorder.peak(of: samples)
            coalescePeak(rms: rms, peak: peak)

            // Stop once the converter has consumed all queued input (it
            // returned fewer frames than capacity AND the queue is empty).
            if io.pendingInputs.isEmpty && status == .inputRanDry { break }
            if outFrames == 0 { break }
        }
    }

    /// The buffers recorded at `rate`: anything else was captured before a
    /// route change and does not belong to the current converter.
    nonisolated static func buffers(_ buffers: [AVAudioPCMBuffer], matchingRate rate: Double) -> [AVAudioPCMBuffer] {
        buffers.filter { abs($0.format.sampleRate - rate) < 0.5 }
    }

    /// On stop, signal end-of-stream once to flush the resampler's filter
    /// delay (the final ~20 ms it was holding) into the file. Called on ioQueue.
    nonisolated private func flushConverterTail() {
        guard let converter = io.converter, let audioFile = io.audioFile else { return }
        let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 8192)
        guard let outBuf else { return }
        var error: NSError?
        _ = converter.convert(to: outBuf, error: &error) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        let outFrames = Int(outBuf.frameLength)
        guard outFrames > 0, let ptr = outBuf.floatChannelData?[0] else { return }
        try? audioFile.write(from: outBuf)
        io.totalSamplesWritten += outFrames
        self.appendToChunkBuffer(Array(UnsafeBufferPointer(start: ptr, count: outFrames)))
    }

    /// Meter coalescing state, shared by ioQueue (`coalescePeak`) and the
    /// main actor (`flushPendingMeter`) — hence the mutex. Held for a handful
    /// of loads and stores, never across the MainActor hop. ioQueue is not
    /// the render thread (the tap callback only enqueues onto it).
    private struct MeterState {
        var pendingRMS: Float = 0
        var pendingPeak: Float = 0
        var lastPublishMs: Int64 = 0
        var publishScheduled = false
    }
    @ObservationIgnored private let meter = Mutex(MeterState())

    /// What `coalescePeak` decided under the mutex; acted on after it.
    private enum MeterAction { case none, schedule, publish(Float, Float) }

    nonisolated private func coalescePeak(rms: Float, peak: Float) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let interval: Int64 = 80          // 12.5 Hz
        let action = meter.withLock { m -> MeterAction in
            // Combine with anything that hasn't been published yet.
            m.pendingRMS = max(m.pendingRMS, rms)
            m.pendingPeak = max(m.pendingPeak, peak)
            if nowMs - m.lastPublishMs < interval {
                let schedule = !m.publishScheduled
                m.publishScheduled = true
                return schedule ? .schedule : .none
            }
            m.lastPublishMs = nowMs
            let r = m.pendingRMS, p = m.pendingPeak
            m.pendingRMS = 0
            m.pendingPeak = 0
            return .publish(r, p)
        }
        switch action {
        case .none:
            break
        case .schedule:
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 80_000_000)
                self?.flushPendingMeter()
            }
        case .publish(let r, let p):
            Task { @MainActor [weak self] in
                self?.publishMeter(rms: r, peak: p)
            }
        }
    }

    @MainActor
    private func flushPendingMeter() {
        let (r, p) = meter.withLock { m -> (Float, Float) in
            m.publishScheduled = false
            let r = m.pendingRMS, p = m.pendingPeak
            m.pendingRMS = 0
            m.pendingPeak = 0
            m.lastPublishMs = Int64(Date().timeIntervalSince1970 * 1000)
            return (r, p)
        }
        publishMeter(rms: r, peak: p)
    }

    @MainActor
    private func publishMeter(rms: Float, peak: Float) {
        if rms > 0 || level > 0 {
            level = max(rms, level * 0.85)
        }
        if peak > 0 || peakHistory.last ?? 0 > 0 {
            var hist = peakHistory
            hist.removeFirst()
            hist.append(peak)
            peakHistory = hist
        }
    }

    /// Quick per-tap peak: max(abs) over the just-resampled chunk.
    nonisolated private static func peak(of samples: [Float]) -> Float {
        var peak: Float = 0
        for s in samples {
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
        }
        return peak
    }

    nonisolated private func appendToChunkBuffer(_ samples: [Float]) {
        let io = self.io
        io.chunkBuffer.append(contentsOf: samples)
        let chunkSize = Int(Self.chunkSeconds * Self.sampleRate)
        while io.chunkBuffer.count >= chunkSize {
            let head = Array(io.chunkBuffer.prefix(chunkSize))
            io.chunkBuffer.removeFirst(chunkSize)
            let startSec = Double(io.totalSamplesWritten - io.chunkBuffer.count - chunkSize) / Self.sampleRate
            liveFeed.yield(Chunk(samples: head, startTimeSeconds: max(0, startSec)))
        }
    }

    nonisolated private static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }

    @MainActor
    private func startTickTask() {
        // One ticker at a time: a pause→resume inside the 100 ms sleep would
        // otherwise leave the old loop alive next to the new one.
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, case .recording = self.state {
                let now = Date()
                self.elapsedMs = Int64(now.timeIntervalSince(self.sessionStart) * 1000) - self.pausedAccumulatedMs
                try? await Task.sleep(nanoseconds: 100_000_000) // 100 ms
            }
        }
    }

    private func makeOutputURL() -> URL {
        let dir = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcriberr/Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = DateFormatter.fileStamp.string(from: Date())
        // Millisecond + random suffix: two starts in the same second must
        // never collide on one path (that produced CoreAudio -54).
        let ms = Int(Date().timeIntervalSince1970 * 1000) % 1000
        let suffix = String(UUID().uuidString.prefix(4))
        return dir.appendingPathComponent("Recording_\(stamp)-\(String(format: "%03d", ms))\(suffix).wav")
    }

    enum RecorderError: LocalizedError {
        case noInput
        case io(String)
        var errorDescription: String? {
            switch self {
            case .noInput: return String(localized: "No audio input available.")
            case .io(let reason): return reason
            }
        }
    }
}

nonisolated private extension DateFormatter {
    static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()
}

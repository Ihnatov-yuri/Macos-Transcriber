import Foundation
import os
@preconcurrency import WhisperKit

/// One native Whisper call's liveness: WhisperKit reports every token it
/// decodes, so a call that is slow can be told from one that is hung.
///
/// Both times are on the awake clock: seconds the Mac slept are not seconds
/// the call ran, and must not end it or mark it stuck.
nonisolated final class WhisperCallProgress: @unchecked Sendable {
    private let last: OSAllocatedUnfairLock<AwakeClock.Stopwatch>
    private let total: AwakeClock.Stopwatch
    /// Set when the decode budget ended the call.
    let gaveUp = OSAllocatedUnfairLock(initialState: false)

    init(clock: @escaping @Sendable () -> TimeInterval = { AwakeClock.now }) {
        total = AwakeClock.Stopwatch(clock: clock)
        last = OSAllocatedUnfairLock(initialState: AwakeClock.Stopwatch(clock: clock))
    }

    func touch() { last.withLock { $0.restart() } }
    var sinceLastToken: TimeInterval { last.withLock { $0.elapsed } }
    var elapsed: TimeInterval { total.elapsed }
}

/// FIFO counting semaphore for Whisper's native calls; a waiter leaves the
/// queue when its task is cancelled.
actor WhisperCallLimiter {
    private var free: Int
    private var waiters: [(id: Int, c: CheckedContinuation<Void, Error>)] = []
    private var nextId = 0

    init(width: Int) { free = max(1, width) }

    func acquire() async throws {
        if free > 0 { free -= 1; return }
        let id = nextId; nextId += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()); return }
                waiters.append((id, c))
            }
        } onCancel: {
            Task { [weak self] in await self?.drop(id) }
        }
    }

    func release() {
        if waiters.isEmpty { free += 1 } else { waiters.removeFirst().c.resume() }
    }

    private func drop(_ id: Int) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).c.resume(throwing: CancellationError())
    }
}

/// OpenAI Whisper (large-v3 unless another model is picked) running locally via WhisperKit (CoreML / ANE).
///
/// The "best Whisper": strongest accuracy of the open Whisper family, ~100
/// languages. Slower than Parakeet (large encoder) but architecturally
/// independent of it — which is exactly what makes it valuable as a second
/// opinion in the Super dual-engine merge: where two *different* recognizers
/// agree, the words are almost certainly right.
///
/// The model is the one picked in Settings (`WhisperModel.selected`,
/// large-v3 by default); it downloads from HuggingFace
/// (argmaxinc/whisperkit-coreml) on first load if it is not on disk yet.
/// `modelPath` is ignored.
actor WhisperBackend: ASRBackend, DetailedTranscribing {
    nonisolated let id = "whisper-large-v3"
    private(set) var isReady = false

    private var pipe: WhisperKit?
    /// The WhisperModel id `pipe` was built from: picking another model in
    /// Settings makes the next load rebuild.
    private var loadedModel: String?

    /// Which chip runs Whisper's two halves.
    ///
    /// Default `ane`: two long Super runs with the decoder on the GPU froze
    /// the Mac (GPU page faults, then screen artifacts). `split` stays
    /// selectable (`whisper.compute`) because it is faster: with both halves on
    /// the Neural Engine (WhisperKit's default) a Super read uses ~0.5 of 12 CPU cores and
    /// leaves the GPU idle, and two tracks read "in parallel" queue for the
    /// one Neural Engine. Measured with `transcriberrcli whisperbench` on
    /// the uk-a slice's two 5-min tracks (M3 Pro):
    ///   ane 296 s · gpu 204 s · split 184 s · encgpu 313 s
    /// The encoder on the GPU drops words (32 deletions against 5 on the mic
    /// track, far-side WER 16.3 → 23.5-24.8%), so it stays on the Neural
    /// Engine. Full Super on the reference slices, ane → split: uk-a 330 →
    /// 233 s, WER 16.5 → 17.1%; uk-b 254 → 173 s, 12.2 → 12.1%.
    enum Placement: String, Sendable {
        /// Encoder and decoder on the Neural Engine (WhisperKit's default).
        case ane
        /// Both on the GPU.
        case gpu
        /// Encoder on the Neural Engine, decoder on the GPU.
        case split
        /// Encoder on the GPU, decoder on the Neural Engine.
        case encgpu

        var computeOptions: ModelComputeOptions {
            switch self {
            case .ane: return ModelComputeOptions()
            case .gpu: return ModelComputeOptions(audioEncoderCompute: .cpuAndGPU, textDecoderCompute: .cpuAndGPU)
            case .split: return ModelComputeOptions(audioEncoderCompute: .cpuAndNeuralEngine, textDecoderCompute: .cpuAndGPU)
            case .encgpu: return ModelComputeOptions(audioEncoderCompute: .cpuAndGPU, textDecoderCompute: .cpuAndNeuralEngine)
            }
        }

        /// `TRANSCRIBERR_WHISPER_COMPUTE` (CLI) or `whisper.compute`.
        static var configured: Placement {
            let raw = ProcessInfo.processInfo.environment["TRANSCRIBERR_WHISPER_COMPUTE"]
                ?? UserDefaults.standard.string(forKey: "whisper.compute")
            return raw.flatMap(Placement.init(rawValue:)) ?? .ane
        }
    }

    private let placement: Placement?

    /// Wall time one chunk call may decode. A healthy 26 s chunk takes 20-40 s
    /// with several in flight; the runner's own deadline is 120 s, and giving
    /// up first keeps a slow decode from ever looking like a hang.
    static var decodeBudget: TimeInterval { setting("TRANSCRIBERR_WHISPER_BUDGET", "whisper.decodeBudget", 100) }

    /// A chunk decode that ran past `decodeBudget` and was stopped.
    struct DecodeBudgetExceeded: LocalizedError, Equatable {
        let chunkSeconds: Double
        let seconds: Double
        var errorDescription: String? {
            String(format: "Whisper ran out of time on a %.0f s part (stopped after %.0f s); the Mac was probably busy.",
                   chunkSeconds, seconds)
        }
    }

    /// Native calls allowed at once. One Neural Engine (or GPU) serves every
    /// call, so more of them in flight only make each slower and fight
    /// Parakeet and the diarizer for the CPU; 0 = no limit.
    static var callWidth: Int { Int(setting("TRANSCRIBERR_WHISPER_WIDTH", "whisper.width", 0)) }

    /// Higher-temperature re-decodes of a chunk Whisper doubts (WhisperKit's
    /// default is 5, i.e. up to six decodes of one chunk).
    static var fallbackCount: Int { Int(setting("TRANSCRIBERR_WHISPER_FALLBACKS", "whisper.fallbacks", 2)) }

    private static func setting(_ env: String, _ key: String, _ fallback: Double) -> Double {
        if let raw = ProcessInfo.processInfo.environment[env], let v = Double(raw) { return v }
        let d = UserDefaults.standard.double(forKey: key)
        return UserDefaults.standard.object(forKey: key) == nil ? fallback : d
    }

    private let limiter: WhisperCallLimiter? = {
        let n = WhisperBackend.callWidth
        return n > 0 ? WhisperCallLimiter(width: n) : nil
    }()

    /// Whether the model download host answers (2 s), checked only when the
    /// model is missing.
    static func canReachModelHost() async -> Bool {
        var req = URLRequest(url: URL(string: "https://huggingface.co")!, timeoutInterval: 2)
        req.httpMethod = "HEAD"
        return (try? await URLSession.shared.data(for: req)) != nil
    }

    /// `placement` nil = the configured one, read at load.
    init(placement: Placement? = nil) { self.placement = placement }

    // MARK: - Lifecycle

    func load(modelPath: URL?) async throws {
        if isReady, pipe != nil, loadedModel == WhisperModel.selected.id { return }
        try await rebuild()
    }

    /// The build in progress. Three chunks that time out together each ask
    /// for a rebuild, and they share this one: actor reentrancy would let
    /// each start its own ~3 GB WhisperKit.
    private var building: Task<Void, Error>?
    /// The model `building` is for. A run cancelled while its model was
    /// still downloading leaves that build going, and the next run may want
    /// another one (Whisper UK vs large-v3): joining it would transcribe
    /// with the wrong model.
    private var buildingFor: String?
    /// Bumped by release(). A build that finishes under an older one drops
    /// its pipeline: storing it and setting `isReady` after the release
    /// would bring the released engine back.
    private var generation = 0

    private func rebuild() async throws {
        let want = WhisperModel.selected.id
        if let building {
            if Self.joins(building: buildingFor, want: want) { return try await building.value }
            // Another model's build: let it end (one WhisperKit at a time),
            // then build ours unless someone already did.
            AppLog.info("whisper", "waiting for the \(buildingFor ?? "?") build to end before loading \(want)")
            _ = try? await building.value
            if self.building == building { self.building = nil }
            // Its run was cancelled meanwhile: no build nobody waits for.
            try Task.checkCancellation()
            if isReady, pipe != nil, loadedModel == WhisperModel.selected.id { return }
            return try await rebuild()
        }
        let gen = generation
        let task = Task { try await self.buildPipe(generation: gen) }
        building = task
        buildingFor = want
        // Only clear OUR build: release() may have detached it already and
        // a later load started a new one.
        defer { if building == task { building = nil } }
        try await task.value
    }

    /// A load joins the build under way only when it is for the same model.
    nonisolated static func joins(building: String?, want: String) -> Bool { building == nil || building == want }

    /// Builds a fresh WhisperKit and swaps it in, with no gap where `pipe`
    /// is nil.
    private func buildPipe(generation gen: Int) async throws {
        var model = WhisperModel.selected
        if !model.isDownloaded, !(await Self.canReachModelHost()), let fallback = WhisperModel.fallback {
            // Offline with the chosen model not on disk: the run would fail
            // outright; a model that is here transcribes it instead.
            AppLog.warn("whisper", "\(model.name) is not downloaded and Hugging Face cannot be reached — using \(fallback.name)")
            model = fallback
        }
        AppLog.info("whisper", "loading Whisper \(model.name)\(model.isDownloaded ? "" : " (downloading \(model.sizeBytes / 1_000_000) MB first)")…")
        let kit: WhisperKit
        do {
            let where_ = placement ?? .configured
            AppLog.info("whisper", "placement: \(where_.rawValue)")
            let own = model.id == WhisperUKModel.id
            if own {
                // Our own build: fetched from its pinned release, checked,
                // then loaded from the folder (WhisperKit downloads only argmaxinc's).
                try await WhisperUKModel.release.ensureDownloaded()
            }
            // On disk: load the folder, no network. By name, WhisperKit runs
            // its downloader on every load, which first asks Hugging Face
            // for the repo's file list even with every file cached; with
            // Hugging Face unreachable that request times out after a minute
            // and the whole Super run fails. The models only
            // change with the app (each version pins them), so the folder
            // is all a load needs. The tokenizer is found in WhisperKit's
            // cache folder the same way.
            let config = own || model.isDownloaded
                ? WhisperKitConfig(modelFolder: model.folder.path, computeOptions: where_.computeOptions,
                                   verbose: false, prewarm: true, download: false)
                : WhisperKitConfig(
                    model: model.id,
                    computeOptions: where_.computeOptions,
                    verbose: false,
                    prewarm: true
                )
            kit = try await WhisperKit(config)
            // Load now, once: `prewarm` leaves the models unloaded, and the
            // first transcribe calls — three chunks at once — would each
            // start loading them (see transcribeTimedSegments).
            if kit.modelState != .loaded { try await kit.loadModels() }
            if own { WhisperUKModel.release.markInUse() }
        } catch {
            AppLog.error("whisper", "load failed: \(error.localizedDescription)")
            throw ASRError.modelLoadFailed(reason: String(describing: error))
        }
        guard generation == gen else {
            AppLog.info("whisper", "released while loading — build discarded")
            throw ASRError.modelLoadFailed(reason: "Whisper was released while loading")
        }
        self.pipe = kit
        self.loadedModel = model.id
        self.isReady = true
        AppLog.info("whisper", "ready")
    }

    /// Wedge recovery: build a fresh pipeline first, then swap it in. The
    /// default release-then-load would leave `pipe` nil for the whole reload,
    /// and every other chunk in flight would fail with "not loaded", killing
    /// the run. The hung call keeps the old pipeline until it returns.
    ///
    /// Only when one of this engine's own calls is stuck: in Super the
    /// runner cannot tell which engine hung, so it asks every engine, and
    /// the healthy ones stay as they are.
    func recoverWedge(modelPath: URL?) async throws {
        let stuck = inFlight.filter { $0.value.sinceLastToken >= ParakeetBackend.stuckCallAge }
        guard !stuck.isEmpty else {
            try await load(modelPath: modelPath)
            return
        }
        AppLog.warn("whisper", "wedge recovery: \(stuck.count) call(s) stuck — rebuilding the pipeline")
        try await rebuild()
        for key in stuck.keys { inFlight[key] = nil }
    }

    /// Native calls running now, by call id.
    private var inFlight: [Int: WhisperCallProgress] = [:]
    private var nextCallId = 0

    private func beginCall(_ progress: WhisperCallProgress) -> Int {
        nextCallId += 1
        inFlight[nextCallId] = progress
        return nextCallId
    }

    private func endCall(_ call: Int) { inFlight[call] = nil }

    func release() async {
        generation += 1
        building = nil
        pipe = nil
        isReady = false
    }

    // MARK: - Audio in

    func transcribeChunk(
        samples: [Float],
        languages: Set<String>,
        translateTo: String?,
        diarize: Bool,
        previousContext: String?,
        speakerHints: [SpeakerHint]
    ) async throws -> String {
        let detailed = try await transcribeDetailed(samples: samples, languages: languages)
        return detailed.text
    }

    func transcribeDetailed(
        samples: [Float],
        languages: Set<String>
    ) async throws -> DetailedTranscription {
        let timed = try await transcribeTimed(samples: samples, languages: languages)
        return DetailedTranscription(text: timed.text, words: timed.words.map(\.word))
    }

    /// A kept segment's span (seconds in the audio it was read from).
    struct SegmentSpan: Sendable { let start: Double; let end: Double }

    func transcribeTimed(
        samples: [Float],
        languages: Set<String>
    ) async throws -> (text: String, words: [TimedWord]) {
        let r = try await transcribeTimedSegments(samples: samples, languages: languages)
        return (r.text, r.words)
    }

    /// The same reading with each word's time in `samples` (seconds). Given
    /// a whole track, WhisperKit runs its own long-form loop: every 30 s
    /// window starts at the last segment it finished, so no word is ever
    /// read from a cut-off scrap (see `EnsembleBackend.prepareLongForm`).
    ///
    /// `progress` (optional) is WhisperKit's own seek progress over
    /// `samples` — how a caller shows a half-hour whole-track reading moving.
    func transcribeTimedSegments(
        samples: [Float],
        languages: Set<String>,
        progress: Progress? = nil
    ) async throws -> (text: String, words: [TimedWord], segments: [SegmentSpan]) {
        guard isReady, let pipe else {
            throw ASRError.modelLoadFailed(reason: "Whisper backend not loaded")
        }
        guard samples.count >= 8_000 else { return ("", [], []) }

        var options = DecodingOptions()
        options.task = .transcribe
        options.temperature = 0
        options.temperatureFallbackCount = Self.fallbackCount
        options.wordTimestamps = true          // per-word probabilities for the merge
        options.language = Self.languageCode(from: languages)
        // NO vocabulary prompt (`promptTokens`), deliberately. Measured on a
        // Ukrainian meeting: WhisperKit decodes prompt tokens one by one, so
        // a 40-token prompt cost +39% run time; it nearly doubled the stock
        // "Дякую за перегляд!" lines on silence, pulled English terms into
        // Cyrillic ("housekeeping" → "хаускіпінг") and dropped real speech.
        // The vocabulary acts in the word vote and the arbitration instead.

        if let limiter { try await limiter.acquire() }
        defer { if let limiter { Task { await limiter.release() } } }
        let callProgress = WhisperCallProgress()
        let call = beginCall(callProgress)
        defer { endCall(call) }
        // Our own TranscribeTask with its own Progress, not `pipe.transcribe`.
        // Chunks run three at a time on ONE WhisperKit (shared gate), and
        // WhisperKit is a plain class whose transcribe swaps a shared
        // `progress` property at the end of every call: two calls finishing
        // together would release the same object twice (a SIGSEGV in
        // swift_release_dealloc under runTranscribeTask). Everything else
        // the task touches is read-only model state.
        // What `transcribe` does first: models (and the tokenizer) load
        // lazily on the first call after a prewarm.
        if pipe.modelState != .loaded { try await pipe.loadModels() }
        guard let tokenizer = pipe.tokenizer else { throw WhisperError.tokenizerUnavailable() }
        let task = pipe.setupTranscribeTask(
            currentTimings: pipe.currentTimings, progress: progress ?? Progress(),
            audioProcessor: pipe.audioProcessor, audioEncoder: pipe.audioEncoder,
            featureExtractor: pipe.featureExtractor, segmentSeeker: pipe.segmentSeeker,
            textDecoder: pipe.textDecoder, tokenizer: tokenizer)
        if options.language == nil, Self.canPreDetect(sampleCount: samples.count) {
            // Several languages selected: Whisper chooses among THOSE only.
            // Auto (none selected): its full guess, with Arabic rescued from
            // the Maltese mislabel (see `resolveAutoLanguage`).
            let allowed = Self.candidateCodes(from: languages)
            if let d = try? await WhisperLanguageProbe.detect(pipe: pipe, tokenizer: tokenizer, samples: samples) {
                let probs = d.probs
                let code = allowed.isEmpty
                    ? Self.resolveAutoLanguage(top: d.top, probs: probs)
                    : Self.pickAllowed(allowed, probs: probs)
                if code != d.top {
                    LanguageOverrideLog.record(from: d.top, to: code)
                    AppLog.info("whisper", String(
                        format: "language %@ (%.2f) → %@ (%.2f)",
                        d.top, probs[d.top] ?? 0, code, probs[code] ?? 0))
                }
                options.language = code
            } else if !allowed.isEmpty {
                AppLog.warn("whisper", "language detection failed — selected languages not enforced on this chunk")
            }
        }
        // Called for every decoded token. It tells wedge recovery the call is
        // alive, and ends a decode that has run past its budget.
        // Chunks only: a whole-track reading (Ukrainian and other long-form
        // languages) legitimately runs for minutes and is watched by token
        // progress alone. A short budget on it doubles the Ukrainian WER.
        let budget: TimeInterval = samples.count > 60 * 16_000 ? .infinity : Self.decodeBudget
        let callback: TranscriptionCallback = { _ in
            callProgress.touch()
            if callProgress.elapsed > budget {
                callProgress.gaveUp.withLock { $0 = true }
                return false
            }
            return nil
        }
        let results = [try await task.run(audioArray: samples, decodeOptions: options, callback: callback)]
        let decodeSeconds = callProgress.elapsed
        if callProgress.gaveUp.withLock({ $0 }) {
            // A chunk that keeps failing WhisperKit's own quality checks is
            // decoded again at up to five higher temperatures, a minute and
            // more of CPU for text that is nearly always a hallucination. The
            // runner would take that for a wedge at 120 s, rebuild the 3 GB
            // pipeline next to the still-running decode, and lose the chunk
            // (measured: 5 recoveries in 15 minutes; the Mac froze). Parakeet's
            // reading of the chunk stands in the vote.
            AppLog.warn("whisper", String(
                format: "gave up on a %.0fs chunk after %.0fs (decode budget)",
                Double(samples.count) / 16_000, decodeSeconds))
            // Thrown, never returned as "": an empty reading looks like
            // silence, so a busy Mac (20 chunks at once in a bench, all past
            // the budget) would give empty text and no error. Super keeps
            // Parakeet's reading of the chunk; a Whisper run retries it once
            // and then says how many parts have no text.
            throw DecodeBudgetExceeded(chunkSeconds: Double(samples.count) / 16_000, seconds: decodeSeconds)
        }
        if decodeSeconds > 20, let t = results.first?.timings {
            AppLog.info("whisper", String(
                format: "slow chunk: %.0fs audio took %.0fs — %d decode loops, %.0f fallbacks, %.0fs of it in fallbacks",
                Double(samples.count) / 16_000, decodeSeconds,
                Int(t.totalDecodingLoops), t.totalDecodingFallbacks, t.decodingFallback))
        }

        let isUkrainian = languages.count == 1 && languages.first?.lowercased() == "ukrainian"
        let chunkSeconds = Double(samples.count) / 16_000
        var words: [TimedWord] = []
        var keptTexts: [String] = []
        var spans: [SegmentSpan] = []
        for result in results {
            for segment in result.segments {
                let segWords = (segment.words ?? []).filter { !TranscriptHygiene.isBlankFill($0.word) }
                let segText = TranscriptHygiene.droppingBlankFill(segWords.isEmpty
                    ? Self.stripSpecialTokens(segment.text)
                    : segWords.map(\.word).joined())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !segText.isEmpty else { continue }
                if let reason = Self.rejectReason(
                    text: segText, avgLogprob: segment.avgLogprob,
                    noSpeechProb: segment.noSpeechProb,
                    chunkSeconds: chunkSeconds) {
                    AppLog.warn("whisper", String(
                        format: "dropping segment (%@; logprob %.2f, no-speech %.2f): %@",
                        reason, segment.avgLogprob, segment.noSpeechProb, String(segText.prefix(60))))
                    continue
                }
                // Observed, never acted on: a user who mixes languages says
                // these letters for real, and no logged run ever showed the
                // drift this was meant to catch.
                if isUkrainian, TranscriptHygiene.nonUkrainianCyrillicShare(segText) > 0.04 {
                    AppLog.info("whisper", String(
                        format: "non-Ukrainian Cyrillic in segment (logprob %.2f): %@",
                        segment.avgLogprob, String(segText.prefix(60))))
                }
                // Whisper scores its own phantoms as confident speech
                // (measured: log-prob −0.1, no-speech 0.00 on a silent
                // track), so the witness has to be the audio. Each stock
                // line is weighed over ITS OWN time range: a "Дякую." the
                // model tacked onto the quiet tail of a chunk full of real
                // speech is exactly the case a whole-chunk measurement
                // cannot see. Long chunks only — in dictation a 2-second
                // "Дякую" is the entire utterance.
                if chunkSeconds >= 8, TranscriptHygiene.isPhantomOnly(segText) {
                    let peak = Self.peakWindowRMS(
                        samples, from: Double(segment.start), to: Double(segment.end))
                    // nil = the segment lies past the end of the real audio.
                    // Whisper pads every window to 30 s with zeros, and these
                    // lines are what it writes over that padding: measured on
                    // a Ukrainian meeting, "Дякую." timed at 29.5-29.6 s in a
                    // 26 s chunk, every time. Nothing was said there.
                    let verdict = peak.map { $0 < Self.phantomPeakRMS ? "dropped as silence" : "kept" }
                        ?? "dropped — past the end of the audio (padding)"
                    AppLog.info("whisper", String(
                        format: "stock line \"%@\" @%.1f-%.1fs — peak RMS %@ → %@",
                        segText, segment.start, segment.end,
                        peak.map { String(format: "%.4f", $0) } ?? "n/a", verdict))
                    if peak.map({ $0 < Self.phantomPeakRMS }) ?? true { continue }
                }
                keptTexts.append(segText)
                spans.append(SegmentSpan(start: Double(segment.start), end: Double(segment.end)))
                for w in segWords {
                    let surface = w.word.trimmingCharacters(in: .whitespaces)
                    guard !surface.isEmpty else { continue }
                    // WhisperKit starts a new "word" at punctuation, so an
                    // intra-word apostrophe or hyphen (Ukrainian "Пам'ятаєш",
                    // "більш-менш") and a clock colon ("10:00") arrive as
                    // separate fragments "'ятаєш" / "-менш" / ":00".
                    // Re-attach them, or the merge join renders "більш -менш".
                    if EnsembleBackend.attachesToPrevious(surface, previous: words.last?.word.surface) {
                        let i = words.count - 1
                        words[i].word.surface += surface
                        words[i].word.norm = TranscriptHygiene.wordKey(words[i].word.surface)
                        words[i].word.confidence = min(words[i].word.confidence, w.probability)
                        words[i].end = Double(w.end)
                        continue
                    }
                    words.append(TimedWord(
                        word: ScoredWord(
                            surface: surface,
                            norm: TranscriptHygiene.wordKey(surface),
                            confidence: w.probability),
                        start: Double(w.start), end: Double(w.end)
                    ))
                }
            }
        }
        let text = keptTexts.joined(separator: " ")
        AppLog.info("whisper", String(
            format: "chunk %.1fs → %d chars, %d scored words",
            Double(samples.count) / 16_000.0, text.count, words.count
        ))
        return (text, words, spans)
    }

    /// Whisper's language guess for a stretch of audio: ISO code and its
    /// probability. One encoder pass (~0.7 s for large-v3), so callers pick
    /// the stretches worth asking about.
    func detectLanguage(samples: [Float]) async throws -> (code: String, probability: Double) {
        guard isReady, let pipe else {
            throw ASRError.modelLoadFailed(reason: "Whisper backend not loaded")
        }
        let call = beginCall(WhisperCallProgress())
        defer { endCall(call) }
        let r = try await pipe.detectLangauge(audioArray: samples)
        return (r.language, exp(Double(r.langProbs[r.language] ?? -.infinity)))
    }

    // MARK: - Text generation (not supported, the text model's job)

    func generateText(
        systemInstruction: String,
        userMessage: String,
        maxTokens: Int
    ) async throws -> String {
        throw ASRError.backendUnavailable(
            reason: "Whisper is speech-to-text only. Text generation uses Gemma 4."
        )
    }

    // MARK: - Helpers

    /// Below this peak a chunk holds no speech loud enough to be a phrase.
    static let phantomPeakRMS: Float = 0.012

    /// Loudest 200 ms window (RMS) over a time range, whole buffer by
    /// default. A range shorter than the window is widened around its
    /// midpoint — a 0.1 s segment measured against the whole chunk would
    /// inherit the loudest speech in it and never read as silence.
    /// Returns nil when the range starts past the end of the buffer: that
    /// is Whisper's zero padding, not audio, and the caller treats it as
    /// stronger evidence than any RMS.
    static func peakWindowRMS(_ samples: [Float], from: Double = 0, to: Double = .infinity) -> Float? {
        let win = 3_200
        var lo = 0, hi = samples.count
        if from > 0 || to.isFinite {
            guard from >= 0, to > from else { return samples.count >= win ? rawPeak(samples, 0, samples.count, win) : 0 }
            let a = Int(from * 16_000)
            guard a < samples.count - win / 2 else { return nil }   // padding
            // Round the SAMPLE index up, not the seconds: rounding `to` to a
            // whole second first would measure up to 1 s past the line, so a
            // phantom right before real speech would be weighed with that
            // speech and kept.
            var b = to.isFinite ? Int((to * 16_000).rounded(.up)) : samples.count
            if b - a < win { let mid = (a + b) / 2; b = mid + win / 2; lo = max(0, mid - win / 2) } else { lo = a }
            hi = min(samples.count, max(b, lo + win))
            // A line in the chunk's last 0.2 s: the window slides back from
            // the end, so a real word there is measured, not read as silence.
            if hi - lo < win, samples.count >= win { lo = max(0, hi - win) }
        }
        guard hi - lo >= win else { return 0 }
        return rawPeak(samples, lo, hi, win)
    }

    private static func rawPeak(_ samples: [Float], _ lo: Int, _ hi: Int, _ win: Int) -> Float {
        var peak: Float = 0
        var i = lo
        while i + win <= hi {
            var e: Float = 0
            for v in samples[i..<(i + win)] { e += v * v }
            peak = max(peak, (e / Float(win)).squareRoot())
            i += win / 2
        }
        return peak
    }

    static func stripSpecialTokens(_ text: String) -> String {
        text.replacing(#/<\|[^|]*\|>/#, with: "")
    }

    /// Reasons to drop a segment outright. Deliberately few: Whisper rates
    /// its own phantoms as confident speech (log-prob −0.1, no-speech 0.00),
    /// so score rules catch little — the evidence-backed work is done by the
    /// sign-off list here, the loudness witness above and the second engine.
    ///   - a subtitle sign-off is never speech;
    ///   - the reference implementation's no-speech rule;
    ///   - a stock line with weak scores, but only in a LONG chunk: in
    ///     dictation a 2-second "Дякую" is the whole utterance, and a short
    ///     utterance scores low without being a phantom.
    static func rejectReason(
        text: String, avgLogprob: Float, noSpeechProb: Float, chunkSeconds: Double
    ) -> String? {
        if TranscriptHygiene.isOutroOnly(text) { return "subtitle sign-off" }
        if noSpeechProb > 0.6, avgLogprob < -1.0 { return "no speech" }
        if chunkSeconds >= 8, TranscriptHygiene.isPhantomOnly(text),
           noSpeechProb > 0.25 || avgLogprob < -0.55 {
            return "phantom line"
        }
        return nil
    }

    /// Whisper's auto-detect on Arabic speech often lands on Maltese (a
    /// Latin-script cousin) or an Arabic-script neighbour, and then writes
    /// Arabic in Latin letters or the wrong script. Seen on a Gulf Arabic
    /// customer-service demo: "u l-labtubat, u also minn STC".
    /// None of these is a language this app's users record, so when one wins
    /// and Arabic has a real share, Arabic it is.
    static func resolveAutoLanguage(top: String, probs: [String: Double]) -> String {
        let lookalikes: Set<String> = ["mt", "ur", "fa", "ps", "sd", "ug", "ku"]
        guard lookalikes.contains(top), let ar = probs["ar"], ar >= 0.05 else { return top }
        return "ar"
    }

    /// Detection reads one 30 s window. Longer audio (a whole-track reading)
    /// is left to WhisperKit, which detects per window; forcing the first
    /// window's language on it would flatten a recording that switches.
    static func canPreDetect(sampleCount: Int) -> Bool { sampleCount <= 32 * 16_000 }

    /// ISO codes of every selected language Whisper knows; empty = Auto.
    static func candidateCodes(from languages: Set<String>) -> [String] {
        languages.compactMap { languageCode(from: [$0]) }.sorted()
    }

    /// The most probable of the allowed languages.
    static func pickAllowed(_ allowed: [String], probs: [String: Double]) -> String {
        allowed.max { (probs[$0] ?? 0) < (probs[$1] ?? 0) } ?? allowed[0]
    }

    /// Whisper wants ISO-639-1 codes; nil = autodetect.
    static func languageCode(from languages: Set<String>) -> String? {
        guard languages.count == 1, let name = languages.first else { return nil }
        switch name.lowercased() {
        case "english":   return "en"
        case "arabic":    return "ar"
        case "ukrainian": return "uk"
        case "dutch":     return "nl"
        case "spanish":   return "es"
        case "french":    return "fr"
        case "german":    return "de"
        case "italian":   return "it"
        case "portuguese": return "pt"
        case "polish":    return "pl"
        case "korean":    return "ko"
        case "japanese":  return "ja"
        case "chinese":   return "zh"
        default:          return nil
        }
    }
}

import Foundation
import Observation

/// Mac port of `asr/TranscriptionJobManager.kt`.
///
/// One job at a time (the engines are loaded once, process-wide). Subsequent enqueues
/// queue and drain in order. Failures stop the current job but don't drop
/// the queue.
/// `@MainActor` on the whole class, not just `runOne`: `statuses`, `queue`,
/// `currentJob` and `currentRecordingId` are mutated from `enqueue`/`cancel`
/// as well as from the main-actor run loop. It also closes a hole in
/// `drain()`, which assigns `currentJob` AFTER creating the task: an
/// off-main caller whose job finished instantly would have its `defer`'s
/// `currentJob = nil` overwritten by that assignment, wedging the queue at
/// "Queued…" for the rest of the session.
@Observable
@MainActor
final class TranscriptionJobManager: @unchecked Sendable {
    struct Status: Sendable, Identifiable {
        let id: UUID                 // recording.id
        var stage: String
        var fraction: Double
        var failed: Bool
        var failureReason: String?
        /// A background refinement: the transcript on screen is the finished
        /// draft, not this run's output.
        var background = false
        /// A plain message for the finished run (language choices).
        var note: String? = nil
    }

    private(set) var statuses: [UUID: Status] = [:]

    private let runner: TranscriptionRunner
    private let repository: RecordingRepository
    private var queue: [(Recording, TranscriptionRunner.Params, (() -> Void)?)] = []
    private var currentJob: Task<Void, Never>?
    /// Which recording `currentJob` is working on, so cancel() can tell the
    /// running job. `fraction > 0` cannot: it is false for the first moments
    /// of a run (and for any run whose stage events haven't advanced the
    /// fraction yet), so cancelling right after pressing Run would remove the
    /// status row but let the job keep running.
    private var currentRecordingId: UUID?
    /// Run queued for a recording once its current job finishes cleanly —
    /// the Super refinement after a meeting's quick draft. In memory only:
    /// if the app quits mid-draft, the draft resumes and the refinement is
    /// simply not done (the user can press Run).
    private var followUps: [UUID: TranscriptionRunner.Params] = [:]

    /// Optional auto-titler. We keep it as a weak indirection so AppContainer
    /// can wire it up after construction without a retain cycle.
    /// Main actor: it is handed live models, and a non-isolated async
    /// closure would run (and could read them) off the main thread.
    var autoTitler: (@MainActor (Recording, [Segment], TranscriptionRunner.Params) async -> Void)?

    /// Called once the queue has been empty for `idleReleaseSeconds`.
    /// AppContainer points this at `BackendFactory.releaseTextIfIdle`.
    ///
    /// Why the queue owns this: auto-titling a run loads the text model,
    /// 5-16 GB resident, and `releaseLocalBackends` has no call site.
    /// The delay is long enough that back-to-back runs
    /// and a preset fired straight after a run keep the engine warm.
    var onIdle: (() async -> Bool)?
    /// Suspends until nothing is rewriting this recording's audio files (mix
    /// rebuild / compression after a recording). AppContainer points this at
    /// `AudioPostProcessTracker.waitUntilIdle` — busy only, never pending:
    /// with auto-transcribe on, that post-processing waits for THIS job to
    /// consume the source. Returns early when the job is cancelled.
    var waitForAudio: ((UUID) async -> Void)?
    /// Set by the container: the post-processing a resumed run's Stop never
    /// ran, started once the run has read the file.
    var finishPostProcessing: ((UUID) -> Void)?
    var markPostProcessPending: ((UUID) -> Void)?
    /// The refinement a resumed run would have had after it, if any.
    var followUpForResumed: ((Recording, TranscriptionRunner.Params) -> TranscriptionRunner.Params?)?

    /// A resumed run is a meeting's first draft (its Stop queued Super after
    /// it): not a refinement itself, nothing finished yet, a meeting file.
    nonisolated static func resumedDraftWantsRefinement(audioPath: String, keepVisibleUntilDone: Bool,
                                                        hasVersions: Bool, backend: BackendFactory.Kind) -> Bool {
        !keepVisibleUntilDone && !hasVersions && backend != .ensemble
            && URL(fileURLWithPath: audioPath).lastPathComponent.hasPrefix("meeting_")
    }
    /// Nothing queued or running — BackendFactory's own text-model idle
    /// release waits for this.
    var isIdle: Bool { queue.isEmpty && currentJob == nil }
    static let idleReleaseSeconds: UInt64 = 120
    private var idleTask: Task<Void, Never>?
    /// Held while the queue has work: a Super run on a long meeting takes
    /// most of an hour with nobody touching the Mac, and idle sleep would
    /// stop it halfway.
    private let keepAwake = IdleAssertion()

    init(runner: TranscriptionRunner, repository: RecordingRepository) {
        self.runner = runner
        self.repository = repository
    }

    /// Only the names the app gives a new recording ("Meeting 26/10/2026,
    /// 13:08", "Recording 2026-10-26 …"). The launch catch-up uses this alone:
    /// it names what has no name yet, and leaves generated titles be.
    nonisolated static func isDefaultTitle(_ title: String) -> Bool {
        // The whole title: a date and perhaps a time, or a file name's
        // stamp. "Meeting 2 with Kees" and "Meeting 26/10/2026 budget" are
        // typed.
        title.range(of: #"^(Meeting|Recording) \d{1,4}[-/.] ?\d{1,2}[-/.] ?\d{1,4}\.?,?(\s+\d{1,2}[:.]\d{2}([:.]\d{2})?(\s?[AaPp]\.?\s?[Mm]\.?)?)?$"#,
                    options: .regularExpression) != nil
            || title.range(of: #"^(Meeting|Recording)_(\d{10,}|\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(-[0-9A-Za-z]+)?)$"#, options: .regularExpression) != nil
    }

    /// A recording nobody has named yet, for the launch catch-up. The app's
    /// own title counts while it starts as a default does: some regions write
    /// dates `isDefaultTitle` does not know, and the parts of a split carry
    /// "(1)" after theirs.
    nonisolated static func isUnnamed(_ title: String, appTitle: String?) -> Bool {
        isDefaultTitle(title) || (appTitle != nil && title == appTitle
            && title.range(of: #"^(Meeting|Recording)[ _]\d"#, options: .regularExpression) != nil)
    }

    /// Whether a finished run may name the recording: only a default title,
    /// or one the app gave it (`Recording.appTitle`). Going by how a title
    /// looks replaced typed ones such as "CBQ weekly".
    nonisolated static func shouldAutoTitle(_ title: String, appTitle: String?) -> Bool {
        isDefaultTitle(title) || (appTitle != nil && title == appTitle)
    }

    /// An imported file's name that a run may replace: a plain one, such as
    /// "New Recording 5".
    nonisolated static func isPlainFileName(_ title: String) -> Bool {
        title.range(of: #"^[A-Za-z0-9 _\-\.]+$"#, options: .regularExpression) != nil
            && !title.contains(" with ") && !title.contains(":") && title.count < 80
    }

    /// Meeting recordings carry a mic-dominance sidecar (<wav>.me.json) —
    /// ground truth for which diarized speaker is the user. Assign the
    /// configured name (Settings → Engines → My name) to the speaker whose
    /// turns overlap the mic timeline most, unless that speaker was already
    /// named by inference or by hand.
    @MainActor
    private func applySelfNameIfMeeting(_ recording: Recording) {
        let myName = (UserDefaults.standard.string(forKey: "ui.myName") ?? "")
            .trimmingCharacters(in: .whitespaces)
        guard !myName.isEmpty else { return }
        let wav = URL(fileURLWithPath: recording.audioPath)
        let sidecar = wav.deletingPathExtension().appendingPathExtension("me.json")
        guard let data = try? Data(contentsOf: sidecar),
              let intervals = try? JSONDecoder().decode([[Double]].self, from: data),
              !intervals.isEmpty else { return }

        var overlap: [String: Double] = [:]
        var total: [String: Double] = [:]
        for seg in recording.segments {
            guard let key = seg.speaker else { continue }
            total[key, default: 0] += max(0, seg.endSeconds - seg.startSeconds)
            for iv in intervals where iv.count == 2 {
                overlap[key, default: 0] += max(0, min(seg.endSeconds, iv[1]) - max(seg.startSeconds, iv[0]))
            }
        }
        guard let best = overlap.max(by: { $0.value < $1.value }),
              best.value >= 3,
              best.value >= 0.3 * (total[best.key] ?? .greatestFiniteMagnitude)
        else {
            AppLog.info("job", "meeting self-name: no speaker matches the mic timeline confidently")
            return
        }
        let alreadyNamed = recording.segments.contains {
            $0.speaker == best.key && ($0.speakerName?.isEmpty == false)
        }
        guard !alreadyNamed else { return }
        try? repository.setSpeakerName(myName, for: best.key, in: recording)
        AppLog.info("job", "meeting self-name: \(best.key) → \(myName) (\(Int(best.value))s mic overlap)")
    }

    @MainActor
    private func autoTitle(recording: Recording, segments: [Segment], params: TranscriptionRunner.Params) async {
        await autoTitler?(recording, segments, params)
    }

    /// `onSourceConsumed` fires exactly once, as soon as the run has fully
    /// decoded `params.file` (and any sidecars) into memory — the earliest
    /// safe point for the caller to compress, rebuild, or delete those files
    /// in the background without racing this job's reads. It also fires if
    /// the job never gets that far (fails/cancels before decode, or is
    /// dropped from the queue), so a waiter can never hang forever.
    func enqueue(_ recording: Recording, params: TranscriptionRunner.Params,
                 followUp: TranscriptionRunner.Params? = nil, onSourceConsumed: (() -> Void)? = nil) {
        // An explicit run replaces any refinement still waiting for this one.
        followUps[recording.id] = followUp
        statuses[recording.id] = Status(
            id: recording.id, stage: params.keepVisibleUntilDone
                ? String(localized: "Super refinement queued…") : String(localized: "Queued…"),
            fraction: 0, failed: false, failureReason: nil, background: params.keepVisibleUntilDone
        )
        queue.append((recording, params, onSourceConsumed))
        repository.savePendingTask(for: recording, params: params)
        idleTask?.cancel()
        idleTask = nil
        drain()
    }

    /// The invite this recording was made in, plus the names that recur in
    /// the user's earlier recordings of meetings with the same people
    /// (recordings that overlap those people's past events).
    ///
    /// Only plain values cross the awaits: the recording may be deleted
    /// while the calendar is read, and EventKit queries and term extraction
    /// run off the main actor.
    private func meetingContext(for recording: Recording) async -> MeetingContext? {
        let ownId = recording.id
        guard let spoken = MeetingContext.recordedInterval(
            audioPath: recording.audioPath, createdAtMillis: recording.createdAtMillis,
            duration: recording.durationSeconds) else { return nil }
        guard var mc = await MeetingContext.lookup(start: spoken.start, end: spoken.end) else { return nil }
        mc.voteTerms = MeetingContext.voteTerms(from: mc.calendarTerms)
        let probe = mc
        let past = await Task.detached(priority: .utility) { MeetingContext.pastEvents(sharing: probe) }.value
        guard !past.isEmpty, let all = try? repository.all() else { return mc }
        let earlier = all.filter { r in
            guard !r.isDeleted, r.id != ownId,
                  let iv = MeetingContext.recordedInterval(audioPath: r.audioPath, createdAtMillis: r.createdAtMillis,
                                                           duration: r.durationSeconds) else { return false }
            return past.contains { $0.intersects(iv) }
        }
        let texts = earlier.map { $0.segments.map(\.text).joined(separator: " ") }
        // The user's own spellings outrank anything an old draft wrote:
        // "Kaico" from earlier transcripts must not stand beside "Kaiko".
        let known = mc.calendarTerms + TranscriptHygiene.vocabularyTerms(languages: [])
        let terms = await Task.detached(priority: .utility) {
            MeetingContext.recurringTerms(in: texts, excluding: known)
        }.value
        mc.pastMeetings = earlier.count
        mc.pastTerms = terms
        mc.voteTerms = MeetingContext.voteTerms(from: mc.calendarTerms)
        return mc
    }

    /// Versions kept for a transcript a run is about to replace.
    static let beforeRefineEngineId = "manual-before-run"

    private static let runningKey = "jobs.runningRecordingId"
    private static let retriedKey = "jobs.retriedRecordingId"

    /// The run that was in flight when the app last died, and whether it
    /// was in flight the time before as well. Moves the marker on, so each
    /// launch reads it once.
    static func takeInterruptedRun(_ defaults: UserDefaults) -> (id: String?, poisoned: Bool) {
        let interrupted = defaults.string(forKey: runningKey)
        let poisoned = interrupted != nil && interrupted == defaults.string(forKey: retriedKey)
        defaults.set(poisoned ? nil : interrupted, forKey: retriedKey)
        defaults.removeObject(forKey: runningKey)
        return (interrupted, poisoned)
    }

    /// The app is quitting on purpose (Quit, an update, a restart). A run
    /// cut short by that did not crash the app: without this, quitting
    /// twice during one long run read as two crashes and the run was
    /// dropped. The pending rows still bring it back at the next launch.
    static func noteCleanQuit(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: runningKey)
        defaults.removeObject(forKey: retriedKey)
    }

    static func markRunning(_ id: UUID, _ defaults: UserDefaults = .standard) {
        defaults.set(id.uuidString, forKey: runningKey)
    }

    /// Re-queue whatever was still waiting (or running) when the app last
    /// went away. Called once at launch.
    func resumePendingTasks() {
        // The run that was IN FLIGHT when the app died gets one more go. If
        // it was in flight the time before as well, it is what kills the app
        // (a native crash in an engine) — drop it instead of crash-looping.
        let (interrupted, poisoned) = Self.takeInterruptedRun(.standard)
        for task in repository.pendingTasks() {
            if poisoned, task.recordingId.uuidString == interrupted {
                AppLog.warn("job", "run for \(task.recordingId.uuidString) interrupted the app twice — not resuming it")
                repository.removePendingTask(task.recordingId)
                continue
            }
            guard let recording = try? repository.get(id: task.recordingId),
                  let backend = BackendFactory.Kind(rawValue: task.backend),
                  // A Gemma-audio run left by an older build: that engine is gone.
                  backend.supportsAudio,
                  FileManager.default.fileExists(atPath: recording.audioPath),
                  !isActive(recording.id)
            else {
                repository.removePendingTask(task.recordingId)
                continue
            }
            AppLog.info("job", "resuming interrupted run recording=\(recording.id.uuidString) backend=\(backend.rawValue)")
            // Its Stop's echo rebuild and compression waited for this run to
            // read the file, in a closure the quit took away.
            // Values, not the model: it can be deleted before this fires.
            var consumed: (() -> Void)?
            if let finish = finishPostProcessing, recording.folder?.isDictation != true,
               Self.needsPostProcessing(audioPath: recording.audioPath) {
                let id = recording.id
                consumed = { finish(id) }
                if let mark = markPostProcessPending { mark(id) }
            }
            let params = TranscriptionRunner.Params(
                file: URL(fileURLWithPath: recording.audioPath),
                backend: backend,
                languages: Set(task.languages.split(separator: ",").map(String.init)),
                translateTo: task.translateTo,
                diarize: task.diarize,
                hybridDiarize: task.hybridDiarize,
                expectedSpeakers: task.expectedSpeakers,
                expectedSpeakersExact: recording.runSpeakersExact ?? false,
                // An interrupted background refinement resumes in the
                // background: as a foreground run its first chunk would wipe
                // the readable draft. (`modelDirectory` is not persisted: every
                // enqueue passes nil and the engines self-resolve.)
                keepVisibleUntilDone: task.keepVisibleUntilDone ?? false
            )
            // A meeting's draft queued at Stop carried its Super refinement in
            // memory only: without this a quit during the draft lost it.
            enqueue(recording, params: params, followUp: followUpForResumed?(recording, params), onSourceConsumed: consumed)
        }
    }

    /// A recording whose Stop never got to its rebuild and compression: the
    /// mix is still the WAV the recorder wrote. Only the recorders' own
    /// files: an imported WAV is never compressed.
    nonisolated static func needsPostProcessing(audioPath: String) -> Bool {
        let url = URL(fileURLWithPath: audioPath)
        let name = url.lastPathComponent
        return url.pathExtension.lowercased() == "wav" && (name.hasPrefix("Recording_") || name.hasPrefix("meeting_"))
    }

    func cancel(_ recordingId: UUID) {
        for entry in queue where entry.0.id == recordingId { entry.2?() }
        followUps.removeValue(forKey: recordingId)
        queue.removeAll { $0.0.id == recordingId }
        repository.removePendingTask(recordingId)
        if currentRecordingId == recordingId {
            currentJob?.cancel()
        }
        statuses.removeValue(forKey: recordingId)
    }

    /// After a cancelled run ends: a row still showing progress belongs to
    /// nothing and would spin for ever. A failure note stays.
    static func dropStatusAfterCancel(_ status: Status?) -> Bool {
        guard let status else { return false }
        return !status.failed && status.fraction < 1
    }

    /// True while a job for this recording is running or queued.
    func isActive(_ recordingId: UUID) -> Bool {
        currentRecordingId == recordingId || queue.contains { $0.0.id == recordingId }
    }

    private func drain() {
        guard currentJob == nil, !queue.isEmpty else {
            if currentJob == nil, queue.isEmpty {
                keepAwake.release()
                scheduleIdleRelease()
            }
            return
        }
        keepAwake.acquire(reason: "Transcribing a recording")
        let (recording, params, onSourceConsumed) = queue.removeFirst()
        let recordingId = recording.id
        currentRecordingId = recordingId
        Self.markRunning(recordingId)
        currentJob = Task { @MainActor [weak self] in
            defer {
                self?.currentJob = nil
                self?.currentRecordingId = nil
                self?.drain()
            }
            await self?.runOne(recording: recording, params: params, onSourceConsumed: onSourceConsumed)
            // Finished, failed or cancelled — all are final. Only a run cut
            // short by the app going away stays pending.
            // (`recordingId`, not `recording.id`: the model may be deleted.)
            self?.repository.removePendingTask(recordingId)
            UserDefaults.standard.removeObject(forKey: Self.runningKey)
            if UserDefaults.standard.string(forKey: Self.retriedKey) == recordingId.uuidString {
                UserDefaults.standard.removeObject(forKey: Self.retriedKey)
            }
            // Queued here — after this job's pending row is gone and before
            // `defer` drains — so the refinement's own row survives a restart.
            if let self, let next = self.followUps.removeValue(forKey: recordingId),
               self.statuses[recordingId]?.failed == false,
               !recording.isDeleted, recording.modelContext != nil {
                AppLog.info("job", "draft done — queuing \(next.backend.rawValue) refinement in the background")
                self.enqueue(recording, params: next)
            }
        }
    }

    private func scheduleIdleRelease() {
        guard onIdle != nil else { return }
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleReleaseSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            guard let self, self.queue.isEmpty, self.currentJob == nil else { return }
            // Skipped because a generation is still using the engine → try
            // again after another quiet period.
            if await self.onIdle?() == false, self.queue.isEmpty, self.currentJob == nil {
                self.scheduleIdleRelease()
            }
        }
    }

    // @MainActor is load-bearing: the repository writes the MAIN
    // ModelContext, and as a nonisolated async method this would hop to a
    // background executor. Concurrent main-context access crashes SwiftData
    // with dynamicCastFailure mid-run.
    @MainActor
    private func runOne(recording: Recording, params: TranscriptionRunner.Params, onSourceConsumed: (() -> Void)?) async {
        // Guaranteed to fire exactly once no matter how the run ends —
        // normal `.sourceConsumed` event, early throw before decode even
        // starts, or cancellation — so a caller awaiting it (to know when a
        // source file is safe to compress/delete) can never hang forever.
        var consumedFired = false
        func fireSourceConsumed() {
            guard !consumedFired else { return }
            consumedFired = true
            onSourceConsumed?()
        }
        defer { fireSourceConsumed() }

        // A Run pressed seconds after Stop (auto-transcribe off) would race
        // the background mix rebuild + compression: the decode would meet a
        // half-written or already-deleted WAV. Wait for it, then use the path the
        // recording points at NOW — the one captured at enqueue may be gone.
        var params = params
        await waitForAudio?(recording.id)
        // Cancelled while waiting: `cancel()` already dropped the status row.
        if Task.isCancelled { return }
        if recording.isDeleted || recording.modelContext == nil {
            statuses.removeValue(forKey: recording.id)
            return
        }
        let current = URL(fileURLWithPath: recording.audioPath)
        if current != params.file, !FileManager.default.fileExists(atPath: params.file.path),
           FileManager.default.fileExists(atPath: current.path) {
            AppLog.info("job", "source moved while queued → \(current.lastPathComponent)")
            params.file = current
        }
        // The calendar invite, looked up now rather than at enqueue: a
        // meeting's draft is queued the moment it stops.
        if params.meetingContext == nil, MeetingContext.isEnabled,
           ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            params.meetingContext = await meetingContext(for: recording)
            // The lookup awaited: the recording may have been deleted since
            // the check above, and every line below touches it.
            if recording.isDeleted || recording.modelContext == nil {
                statuses.removeValue(forKey: recording.id)
                return
            }
            // Cancelled during the lookup: `cancel()` already dropped the row.
            if Task.isCancelled { return }
        }

        // Rescue snapshot: if the current transcript was never versioned
        // (e.g. produced by an older build), preserve it before wiping —
        // deduped inside snapshotVersion, so post-run snapshots don't double.
        if !recording.segments.isEmpty {
            let prevId = recording.transcribedWithBackend ?? "unknown"
            // "gemma4-litert" names the text model; a transcript with it
            // was made by the retired Gemma audio engine.
            let prevLabel = prevId == BackendFactory.Kind.localText.rawValue
                ? "Gemma 4 audio (LiteRT)"
                : BackendFactory.Kind(rawValue: prevId)?.storedName ?? "Earlier run (\(prevId))"
            try? repository.snapshotVersion(of: recording, engineId: prevId, engineLabel: prevLabel)
        }
        // Stamped when the run first PRODUCES something, not up front: a run
        // that fails before any output (missing API key, model missing) would
        // leave the old transcript labelled with the engine and language of
        // the failed attempt, and the next rescue snapshot would copy that.
        var stamped = false
        func stampRunMetadata() {
            guard !stamped else { return }
            stamped = true
            recording.transcribedWithBackend = params.backend.rawValue
            recording.translateToEnglish = (params.translateTo == "English")
            // Lock the language actually used for THIS run onto the recording
            // itself, rather than leaving Library/Detail to fall back to the
            // global "last selected" picker — which may have since moved on to
            // a different recording and would then show the wrong language for
            // this one. Empty (auto) or multi-language hints leave sourceLanguage
            // nil: there's no detected-language signal to report, and a set of
            // hints isn't a single language, so neither is safe to claim as fact.
            recording.runLanguages = params.languages.isEmpty ? nil : params.languages.sorted().joined(separator: ",")
            recording.sourceLanguage = params.languages.count == 1 ? params.languages.first : nil
        }
        AppLog.info("job", "starting recording=\(recording.id.uuidString) backend=\(params.backend.rawValue)")
        LanguageOverrideLog.reset()
        RunGapLog.reset()

        var wipedOldTranscript = false
        // Before the run: it names the Whisper model only while it runs.
        let engineLabel = params.backend.runLabel(languages: params.languages)
        let stream = runner.run(params)
        var allSegments: [Segment] = []
        var runDisputes: [WordDispute] = []
        do {
            for try await event in stream {
                // Events yielded before a Cancel still arrive after it. One
                // of them used to put the status row back, as a run that
                // never ends, or wipe the transcript the user chose to keep.
                if Task.isCancelled { break }
                // The recording can be deleted mid-run (library context
                // menu, detail MORE menu, the split flow's "Delete
                // Original"). Cancellation is cooperative and a chunk in
                // flight still yields its .segments afterwards — writing
                // those into a deleted model is a SwiftData crash. Stop
                // touching it the moment it's gone.
                if recording.isDeleted || recording.modelContext == nil {
                    AppLog.warn("job", "recording deleted mid-run — abandoning job")
                    statuses.removeValue(forKey: recording.id)
                    return
                }
                switch event {
                case .stage(let text, let fraction):
                    statuses[recording.id] = Status(
                        id: recording.id,
                        stage: params.keepVisibleUntilDone
                            ? String(localized: "Super: \(text)", comment: "Run progress of a background Super refinement; the stage follows") : text,
                        fraction: fraction >= 0 ? fraction : (statuses[recording.id]?.fraction ?? 0),
                        failed: false,
                        failureReason: nil,
                        background: params.keepVisibleUntilDone
                    )
                case .sourceConsumed:
                    fireSourceConsumed()
                case .partialText:
                    continue
                case .disputes(let d):
                    runDisputes = d
                case .segments(_, let raws):
                    // LAZY WIPE: the old transcript survives until the new
                    // run actually produces output. An interrupted run that
                    // never got this far leaves the previous transcript
                    // completely untouched (no heal needed).
                    if params.keepVisibleUntilDone {
                        allSegments.append(contentsOf: raws.map { raw in
                            Segment(startSeconds: raw.startSeconds, endSeconds: raw.endSeconds, text: raw.text,
                                    speaker: raw.speakerKey, speakerName: raw.speakerName)
                        })
                        continue
                    }
                    if !wipedOldTranscript {
                        // Edits made while the model loaded are newer than
                        // the rescue snapshot taken at the start.
                        try? repository.snapshotVersion(of: recording, engineId: Self.beforeRefineEngineId,
                                                        engineLabel: String(localized: "Before this run"))
                        try? repository.clearSegments(of: recording)
                        wipedOldTranscript = true
                        // The old run's disputes describe the text just wiped.
                        recording.disputesJSON = nil
                    }
                    stampRunMetadata()
                    // Live append: turn raws into Segments and persist now.
                    let segs = raws.map { raw in
                        Segment(
                            startSeconds: raw.startSeconds,
                            endSeconds: raw.endSeconds,
                            text: raw.text,
                            speaker: raw.speakerKey,
                            speakerName: raw.speakerName
                        )
                    }
                    do {
                        try repository.appendSegments(segs, to: recording)
                        allSegments.append(contentsOf: segs)
                    } catch {
                        // Non-fatal: keep going so a single save hiccup doesn't kill the run.
                    }
                case .replaceSegments(let start, let end, let raws):
                    // Second-pass refinement: swap out segments in this window.
                    let segs = raws.map { raw in
                        Segment(
                            startSeconds: raw.startSeconds,
                            endSeconds: raw.endSeconds,
                            text: raw.text,
                            speaker: raw.speakerKey,
                            speakerName: raw.speakerName
                        )
                    }
                    // Same-track splice, like the store's: in a split-track
                    // meeting a time-only removal would drop the other track's
                    // rows in this window.
                    let replaces = RecordingRepository.refinementReplaces(
                        start, end, replacementSpeakers: segs.map(\.speaker))
                    if params.keepVisibleUntilDone {
                        allSegments.removeAll { replaces($0.startSeconds, $0.endSeconds, $0.speaker) }
                        allSegments.append(contentsOf: segs)
                        continue
                    }
                    do {
                        try repository.replaceSegmentsInRange(start, end, with: segs, for: recording)
                        allSegments.removeAll { replaces($0.startSeconds, $0.endSeconds, $0.speaker) }
                        allSegments.append(contentsOf: segs)
                    } catch {
                        AppLog.warn("job", "replace failed: \(error.localizedDescription)")
                    }
                case .done(let finalRaws):
                    // A run that produced NOTHING is not a success. Without
                    // this, an all-silence file (or a run whose every chunk
                    // wedged twice and returned "") would leave the previous
                    // transcript in place, stamp a version row with the
                    // engine that produced zero output, and report "Done.":
                    // the user would see an unchanged transcript and a bogus
                    // entry in VERSIONS.
                    if finalRaws.isEmpty && allSegments.isEmpty {
                        // A background refinement never touched the draft on
                        // screen, so that draft is still the transcript.
                        let stage = params.keepVisibleUntilDone
                            ? String(localized: "Failed: Super transcribed no speech — draft kept")
                            : String(localized: "Failed: no speech transcribed")
                        AppLog.warn("job", params.keepVisibleUntilDone
                            ? "background run produced no segments — keeping the draft"
                            : "run finished with no transcript at all — reporting failure")
                        statuses[recording.id] = Status(
                            id: recording.id, stage: stage,
                            fraction: 1.0, failed: true, failureReason: "no speech transcribed",
                            background: params.keepVisibleUntilDone
                        )
                        return
                    }
                    // The finalize step runs AFTER per-chunk segments were
                    // persisted: it assigns speakers, coalesces chunk slices
                    // into per-speaker turns, and infers speaker names. Its
                    // payload is the authoritative transcript — replace the
                    // live-appended rows with it whenever it differs.
                    stampRunMetadata()
                    if params.keepVisibleUntilDone {
                        // Nothing of this run is on screen yet: swap it in whole.
                        let segs = finalRaws.isEmpty
                            ? allSegments.sorted { $0.startSeconds < $1.startSeconds }.map {
                                Segment(startSeconds: $0.startSeconds, endSeconds: $0.endSeconds, text: $0.text,
                                        speaker: $0.speaker, speakerName: $0.speakerName) }
                            : finalRaws.map { raw in
                                Segment(startSeconds: raw.startSeconds, endSeconds: raw.endSeconds, text: raw.text,
                                        speaker: raw.speakerKey, speakerName: raw.speakerName) }
                        do {
                            // The draft stays open for editing while Super
                            // runs, and its start-of-run snapshot predates
                            // those edits: keep them as a version first
                            // (a no-op for an untouched draft).
                            try repository.snapshotVersion(of: recording, engineId: Self.beforeRefineEngineId,
                                                           engineLabel: String(localized: "Draft, before Super"))
                            try repository.clearSegments(of: recording)
                            try repository.appendSegments(segs, to: recording)
                            allSegments = segs
                            AppLog.info("job", "background run replaced the draft with \(segs.count) segments")
                        } catch {
                            AppLog.warn("job", "background replace failed: \(error.localizedDescription)")
                        }
                    }
                    let differs = !params.keepVisibleUntilDone && (finalRaws.count != allSegments.count
                        || finalRaws.contains { $0.speakerKey != nil || $0.speakerName != nil }
                        || zip(finalRaws, allSegments).contains { $0.text != $1.text })
                    if !finalRaws.isEmpty && differs {
                        let segs = finalRaws.map { raw in
                            Segment(
                                startSeconds: raw.startSeconds,
                                endSeconds: raw.endSeconds,
                                text: raw.text,
                                speaker: raw.speakerKey,
                                speakerName: raw.speakerName
                            )
                        }
                        do {
                            try repository.clearSegments(of: recording)
                            try repository.appendSegments(segs, to: recording)
                            allSegments = segs
                            AppLog.info("job", "reconciled to \(segs.count) finalized segments (speakers/turns/names)")
                        } catch {
                            AppLog.warn("job", "final reconcile failed: \(error.localizedDescription)")
                        }
                    }
                    applySelfNameIfMeeting(recording)
                    // Saved people next, so the version below already
                    // carries their names. Never fails the run.
                    if !PeopleStore.shared.load().isEmpty {
                        let id = recording.id
                        statuses[id]?.stage = String(localized: "Finding people…")
                        await PeopleNamer.apply(to: recording, repository: repository)
                        // Seconds to minutes went by: the recording may have
                        // been deleted (isDeleted resets after a save, so the
                        // context is the reliable sign) or the run cancelled.
                        if recording.modelContext == nil || recording.isDeleted || Task.isCancelled {
                            statuses.removeValue(forKey: id)
                            AppLog.info("job", "recording gone or run cancelled while finding people; stopped")
                            return
                        }
                    }
                    // Replaced on every run: an older run's disputes would
                    // underline words the new transcript no longer has.
                    recording.disputesJSON = DisputeIndex.encode(runDisputes)
                    recording.meetingContextJSON = MeetingContext.encode(params.meetingContext)
                    // Every completed run becomes an immutable version tagged
                    // with its engine, so runs from different engines can be
                    // compared (Detail → VERSIONS) and restored.
                    do {
                        try repository.snapshotVersion(
                            of: recording,
                            engineId: params.backend.rawValue,
                            engineLabel: params.backend.finishedRunLabel(engineLabel)
                        )
                    } catch {
                        AppLog.warn("job", "version snapshot failed: \(error.localizedDescription)")
                    }
                    try? TranscriptExporter.export(recording: recording)
                    let notes = [RunGapLog.message(RunGapLog.take()),
                                LanguageOverrideLog.message(LanguageOverrideLog.take())]
                        .compactMap { $0 }.joined(separator: " ")
                    let note: String? = notes.isEmpty ? nil : notes
                    if let note { AppLog.info("job", "run note: \(note)") }
                    statuses[recording.id] = Status(
                        id: recording.id, stage: String(localized: "Done.", comment: "Run progress: finished"), fraction: 1.0, failed: false, failureReason: nil,
                        note: note
                    )
                    // Auto-title: only if the title still looks like a default.
                    if !allSegments.isEmpty, Self.shouldAutoTitle(recording.title, appTitle: recording.appTitle) {
                        Task { @MainActor [weak self] in
                            await self?.autoTitle(recording: recording, segments: allSegments, params: params)
                        }
                    }
                case .failed(let reason):
                    AppLog.error("job", "stream emitted .failed: \(reason)")
                    statuses[recording.id] = Status(
                        id: recording.id, stage: String(localized: "Failed: \(reason)"),
                        fraction: 1.0, failed: true, failureReason: reason
                    )
                }
            }
            // A cancelled consumer ends the stream quietly instead of
            // throwing, so the catch below never sees a user's Cancel.
            if Task.isCancelled {
                AppLog.warn("job", "cancelled")
                // Not when the recording is queued again already: that row
                // ("Queued…") belongs to the new run.
                if !queue.contains(where: { $0.0.id == recording.id }),
                   Self.dropStatusAfterCancel(statuses[recording.id]) { statuses.removeValue(forKey: recording.id) }
            }
        } catch is CancellationError {
            AppLog.warn("job", "cancelled")
            statuses[recording.id] = Status(
                id: recording.id, stage: String(localized: "Cancelled.", comment: "Run progress: the user cancelled the run"), fraction: 1.0, failed: true, failureReason: "cancelled"
            )
        } catch {
            AppLog.error("job", "threw: \(error.localizedDescription)")
            statuses[recording.id] = Status(
                id: recording.id, stage: String(localized: "Failed: \(error.localizedDescription)"),
                fraction: 1.0, failed: true, failureReason: error.localizedDescription
            )
        }
    }
}

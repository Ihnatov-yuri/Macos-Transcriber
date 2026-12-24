import AppKit
import Foundation
import Observation
import SwiftData

/// Hand-rolled DI container.
/// Mirrors `data/AppContainer.kt` in the Android app: one per process,
/// owns everything that's expensive or stateful (engines, recorders, repos).
/// `@MainActor` removed deliberately. macOS 26.5's _SwiftData_SwiftUI
/// `EmbeddedDynamicPropertyBox` crashes (`swift_task_isMainExecutorImpl` →
/// `objc_opt_class` at 0x1e) when an `@MainActor @Observable` class is
/// placed into the SwiftUI environment alongside `.modelContainer()`. The
/// class still needs `@unchecked Sendable` so it can ride the environment
/// safely — every property below is actually accessed only from MainActor
/// in practice, but the *type* must not declare actor isolation.
@Observable
nonisolated final class AppContainer: @unchecked Sendable {
    /// The one live container, for entry points that SwiftUI doesn't hand
    /// an environment to (App Intents).
    nonisolated(unsafe) static weak var shared: AppContainer?

    // MARK: - Persistence
    let modelContainer: ModelContainer
    let repository: RecordingRepository
    /// Shared with `RecordModel`'s background post-processing task so
    /// `RecordingRepository.merge` can wait out an in-flight rebuild/compress
    /// on either source recording instead of racing its file reads.
    let audioPostProcessTracker = AudioPostProcessTracker()

    // MARK: - Stores (persistent preferences)
    let promptStore: PromptStore
    let presetStore: PresetStore
    let snippetStore: SnippetStore
    let uiPrefs: UIPrefs
    let apiKeys: APIKeyStore

    // MARK: - Audio
    let recorder: WavRecorder
    let meetingRecorder: MeetingRecorder
    let audioPlayer: AudioPlayerController

    // MARK: - ASR
    let backendFactory: BackendFactory
    let modelDownloader: ModelDownloader
    let diarizationRunner: DiarizationRunner
    let transcriptionRunner: TranscriptionRunner
    let postProcessor: PostProcessor
    let jobManager: TranscriptionJobManager
    /// Kept alive for the app's lifetime; see init.
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    // MARK: - Dictation
    let dictationSettings: DictationSettings
    let dictation: DictationController

    /// The Record screen's model: one per app, not per window. A window
    /// closed during a recording used to take the model with it, and the
    /// next window showed an idle screen over a capture nothing could stop.
    @MainActor var recordModel: RecordModel {
        if let cachedRecordModel { return cachedRecordModel }
        let model = RecordModel(container: self)
        cachedRecordModel = model
        return model
    }
    @ObservationIgnored @MainActor private var cachedRecordModel: RecordModel?
    /// The model if a window ever asked for it; nil means nothing records.
    @MainActor var activeRecordModel: RecordModel? { cachedRecordModel }

    // MARK: - Updates
    let updates = UpdateChecker()

    // MARK: - Cross-screen signals
    /// Bumped by File → New Recording (⌘N). AppShell watches it to switch to
    /// the Record section; RecordView consumes `pendingNewRecording` to
    /// actually start recording once it's on screen. The counter alone is
    /// not enough: a RecordView created AFTER the bump never sees a change.
    private(set) var newRecordingRequested = 0
    /// Bumped when the menu bar (or a shortcut) wants the Dictate screen.
    private(set) var dictatePaneRequested = 0
    private(set) var settingsPaneRequested = 0
    /// Read by a main window that opens because of the request.
    var settingsPanePending = false
    /// Bumped to open Settings at Models (the prompt shown when no text
    /// model is downloaded).
    private(set) var modelsPaneRequested = 0
    /// Set with the request, cleared by Settings once it has scrolled: a
    /// Settings screen built after the bump (the request switched to it)
    /// never sees the counter change.
    var pendingModelsScroll = false
    /// Bumped to bring People forward; `pendingPerson` is whose page to
    /// open (nil for the overview), consumed by PeopleView like
    /// `pendingNewRecording` above.
    private(set) var peoplePaneRequested = 0
    var pendingPerson: UUID?
    /// The recording open in Library, kept here so leaving for People (a
    /// speaker's page) and coming back reopens it.
    var librarySelection: UUID?
    /// Bumped when a recording's audio is rewritten in place (a mic-mode
    /// rebuild can end at the same path), so the player loads it again.
    var audioRevisions: [UUID: Int] = [:]
    /// "Ask your meetings": survives leaving the Library.
    let meetingAsk = MeetingAskSession()
    /// Bumped by File > Delete Recording… (⌘⌫): Library asks to delete
    /// the recording open there.
    private(set) var deleteRecordingRequested = 0
    var pendingNewRecording = false
    /// A recording a crash cut short within the last hours, found at launch:
    /// the window asks whether to carry on with it.
    var interruptedRecording: InterruptedRecording?
    /// Set with `requestNewRecording` when the user chose to carry on: the
    /// Record screen starts a recording that Stop joins to this one.
    var pendingContinuation: InterruptedRecording?
    /// Recordings being joined after a crash: the Library treats them as a
    /// merge in progress (no delete, no run) until the join is done.
    var joiningIDs: Set<UUID> = []

    /// The unit-test host launches this same app. It must not act like a
    /// second running copy: no global hotkey (both copies would paste), no
    /// mic prewarm, no writes to the user's real library, no model loads.
    static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || selfTest != nil

    /// `TRANSCRIBERR_SELFTEST=meetingmove`: the app runs `MeetingMoveCheck`
    /// with its own permissions and quits (see `MeetingSelfTest`). Treated
    /// as a test host: in-memory store, no hotkeys, its own log.
    static let selfTest = ProcessInfo.processInfo.environment["TRANSCRIBERR_SELFTEST"]

    /// The test host is the app itself, launched by xcodebuild: on the
    /// named store it opened the user's real library while every test ran.
    /// Tests build their own containers; the host needs none on disk.
    static func storeConfiguration(schema: Schema, testHost: Bool) -> ModelConfiguration {
        testHost
            ? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            : ModelConfiguration("Transcriberr", schema: schema)
    }

    /// Built once, by the App's own init, on the main actor — the main
    /// ModelContext and the `@MainActor` job manager are created right here.
    @MainActor
    init() {
        let schema = Schema(TranscriberrSchema.models)
        let config = Self.storeConfiguration(schema: schema, testHost: Self.isTestHost)
        let mc: ModelContainer
        do {
            mc = try ModelContainer(for: schema, configurations: config)
        } catch {
            fatalError("ModelContainer init failed: \(error)")
        }
        modelContainer = mc
        // MAIN context, not a private one: the UI's @Query lives on the
        // main context, and mutating view-context objects from a parallel
        // context is a silent no-op in SwiftData (it breaks library delete,
        // version restore, segment cleanup and title saves). One shared
        // context rules out that whole class of bug.
        repository = RecordingRepository(
            context: mc.mainContext,
            postProcessTracker: audioPostProcessTracker
        )

        // Before UIPrefs / DictationSettings read the engine choices.
        if !Self.isTestHost {
            ParakeetUKModel.adoptMovedEngineChoices()
            // A newer Parakeet UK or Whisper UK release downloaded last
            // session takes over now, before any engine can open the files.
            ParakeetUKModel.applyPendingUpdate()
            WhisperUKModel.release.applyPendingUpdate()
        }
        promptStore   = PromptStore()
        presetStore   = PresetStore()
        snippetStore  = SnippetStore()
        uiPrefs       = UIPrefs()
        apiKeys       = APIKeyStore()

        recorder = WavRecorder()
        meetingRecorder = MeetingRecorder()
        audioPlayer = AudioPlayerController()

        backendFactory = BackendFactory(
            prompts: promptStore,
            apiKeys: apiKeys
        )
        modelDownloader = ModelDownloader()
        diarizationRunner = DiarizationRunner()
        transcriptionRunner = TranscriptionRunner(
            factory: backendFactory,
            prompts: promptStore,
            diarization: diarizationRunner
        )
        postProcessor = PostProcessor(
            factory: backendFactory,
            prompts: promptStore,
            presets: presetStore,
            snippets: snippetStore
        )
        jobManager = TranscriptionJobManager(runner: transcriptionRunner, repository: repository)

        dictationSettings = DictationSettings()
        dictation = DictationController(
            settings: dictationSettings,
            factory: backendFactory,
            prompts: promptStore,
            repository: repository,
            uiPrefs: uiPrefs,
            recorder: recorder,
            meetingRecorder: meetingRecorder
        )
        // Hotkey monitors and the HUD panel want a running app — defer to
        // the first run-loop turn rather than doing AppKit work inside init.
        dictation.onShowPane = { [weak self] in self?.requestDictatePane() }
        AppContainer.shared = self
        if !Self.isTestHost {
            Task { @MainActor [weak self] in
                self?.dictation.bootstrap()
            }
        }

        // Wire auto-titler after construction so we can capture `self`.
        let jobs = jobManager
        jobs.autoTitler = { [weak self] recording, segments, _ in
            guard let self else { return }
            await self.generateAutoTitle(for: recording, segments: segments)
        }
        // Hand the multi-gigabyte text model back once the queue has been
        // quiet for a while.
        jobs.waitForAudio = { [weak self] id in
            await self?.audioPostProcessTracker.waitUntilIdle(id)
        }
        jobs.followUpForResumed = { [weak self] recording, params in
            guard let self, TranscriptionJobManager.resumedDraftWantsRefinement(
                audioPath: recording.audioPath, keepVisibleUntilDone: params.keepVisibleUntilDone,
                hasVersions: !recording.versions.isEmpty, backend: params.backend) else { return nil }
            return RecordModel.params(file: params.file, container: self, languages: params.languages, isMeeting: true).1
        }
        jobs.markPostProcessPending = { [weak self] id in
            guard let tracker = self?.audioPostProcessTracker else { return }
            Task { await tracker.markPending(id) }
        }
        jobs.finishPostProcessing = { [weak self] id in
            guard let self else { return }
            Task { @MainActor in
                // Looked up again now: deleted, or already processed, since.
                guard let recording = try? self.repository.get(id: id), !recording.isDeleted,
                      TranscriptionJobManager.needsPostProcessing(audioPath: recording.audioPath) else {
                    await self.audioPostProcessTracker.clearPending(id)
                    return
                }
                let main = URL(fileURLWithPath: recording.audioPath)
                let isMeeting = AudioCompressor.sidecarURL(for: main, kind: "mic") != nil
                _ = await RecordModel.finishPostProcessing(
                    container: self, recording: recording, mainURL: main, wasMeeting: isMeeting)
            }
        }
        jobs.onIdle = { [weak self] in
            await self?.backendFactory.releaseTextIfIdle() ?? true
        }
        backendFactory.textReleaseAllowed = { [weak jobs] in jobs?.isIdle ?? true }
        // macOS says memory is short: the idle engine is the cheapest thing
        // to give back. A running job or generation keeps it.
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            AppLog.info("app", "memory pressure — releasing the idle text model")
            Task { await self?.backendFactory.releaseTextIfQuiet() }
        }
        pressure.resume()
        memoryPressureSource = pressure

        // Anonymous new-release check (see UpdateChecker). Not under the
        // unit-test host.
        if !Self.isTestHost {
            updates.start()
            ModelCatalog.excludeModelsFromBackup()
            ModelCatalog.removeRetiredModels()
            // Look for newer Parakeet UK and Whisper UK releases (they take over at the next launch).
            let updates = self.updates
            ParakeetUKModel.startUpdateLoop { await MainActor.run { updates.autoCheck } }
            WhisperUKModel.startUpdateLoop { await MainActor.run { updates.autoCheck } }
        }

        // Self-heal transcripts lost to interrupted runs (app updated or
        // quit mid-transcription after the run's initial wipe). Not under
        // the unit-test host: it opens the user's real store.
        if !Self.isTestHost {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let healed = self.repository.healEmptyTranscripts()
                if healed > 0 { AppLog.info("app", "restored \(healed) transcript(s) from versions") }
                // Before resuming runs: a row left pointing at a WAV the
                // compressor already deleted would be dropped as "audio missing".
                let repointed = self.repository.healMissingAudioPaths()
                if repointed > 0 { AppLog.info("app", "repointed \(repointed) recording(s) at their compressed audio") }
                AudioCompressor.removeStalePartials(in: WavRepair.recordingsDirectory)
                self.jobManager.resumePendingTasks()
                // Taken now, before the crash repair below adds rows of its own
                // (those get the launch question instead).
                let owed = self.postProcessingOwed()
                if !owed.isEmpty {
                    Task { @MainActor [weak self] in await self?.catchUpPostProcessing(owed) }
                }
                // Recordings cut short by a crash: fix their WAV headers and
                // give them a library row. The candidate list is taken here,
                // before anything can record, so a capture started while the
                // repair runs writes a new file that is not on it.
                if !self.recorder.isCapturing, !self.meetingRecorder.isCapturing {
                    let candidates = WavRepair.candidates(in: WavRepair.recordingsDirectory)
                    let repaired = await Task.detached(priority: .utility) { WavRepair.repairAll(candidates) }.value
                    let recovered = WavRepair.importOrphans(repaired, into: self.repository)
                    if !recovered.isEmpty { AppLog.info("app", "recovered \(recovered.count) interrupted recording(s)") }
                    if let offer = RecordingResume.offer(from: recovered.map(RecordingResume.interrupted)),
                       !self.recorder.isCapturing, !self.meetingRecorder.isCapturing {
                        self.interruptedRecording = offer
                    }
                }
            }
        }

        // Name recordings whose run finished without a title, once the
        // launch work has settled.
        if !Self.isTestHost {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(45))
                await self?.retitleMissed()
            }
        }

        // Pre-warm Parakeet (the default speech-to-text engine). First-ever
        // launch downloads ~1 GB of CoreML models from HuggingFace; after
        // that this is a fast cache load, and every Run/live session starts
        // instantly. Parakeet UK instead of stock when it is the default.
        // Tests that need an engine load their own.
        if !Self.isTestHost {
            let warm: BackendFactory.Kind = uiPrefs.defaultBackend == .parakeetUK ? .parakeetUK : .parakeet
            Task { [weak self] in
                guard let self else { return }
                let backend = self.backendFactory.backend(for: warm)
                if await !backend.isReady {
                    try? await backend.load(modelPath: nil)
                }
            }
        }
    }

    // MARK: - Post-processing a quit cut short

    private static let postProcessTriedKey = "postProcess.catchUpTried"

    /// Recordings of the last two weeks whose Stop never got to the echo
    /// rebuild and compression (the app quit in the seconds after Stop),
    /// with no run coming that would do it. Tried once each.
    @MainActor
    private func postProcessingOwed() -> [UUID] {
        let since = Int64(Date().addingTimeInterval(-14 * 86_400).timeIntervalSince1970 * 1000)
        let pending = Set(repository.pendingTasks().map(\.recordingId))
        let tried = UserDefaults.standard.dictionary(forKey: Self.postProcessTriedKey) as? [String: Int64] ?? [:]
        return ((try? repository.all()) ?? []).filter {
            Self.owesPostProcessing(audioPath: $0.audioPath, createdAtMillis: $0.createdAtMillis, since: since,
                                    isDictation: $0.folder?.isDictation == true,
                                    queued: pending.contains($0.id) || jobManager.isActive($0.id),
                                    tried: tried[$0.id.uuidString] != nil)
        }.map(\.id)
    }

    nonisolated static func owesPostProcessing(audioPath: String, createdAtMillis: Int64, since: Int64,
                                               isDictation: Bool, queued: Bool, tried: Bool) -> Bool {
        createdAtMillis >= since && !isDictation && !queued && !tried
            && TranscriptionJobManager.needsPostProcessing(audioPath: audioPath)
            && FileManager.default.fileExists(atPath: audioPath)
    }

    @MainActor
    private func catchUpPostProcessing(_ ids: [UUID]) async {
        var tried = (UserDefaults.standard.dictionary(forKey: Self.postProcessTriedKey) as? [String: Int64] ?? [:])
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        tried = tried.filter { now - $0.value < 14 * 86_400_000 }
        AppLog.info("app", "finishing \(ids.count) recording(s) a quit left uncompressed")
        // Owed from the start: a merge or split of one of them waits.
        for id in ids { await audioPostProcessTracker.markPending(id) }
        for id in ids {
            // Something else rewriting its files (a mic-mode change) first.
            await audioPostProcessTracker.waitUntilIdle(id)
            guard let recording = try? repository.get(id: id), !recording.isDeleted,
                  TranscriptionJobManager.needsPostProcessing(audioPath: recording.audioPath),
                  !jobManager.isActive(id) else {
                await audioPostProcessTracker.clearPending(id)
                continue
            }
            // Noted before the work: a try that crashes counts too.
            tried[id.uuidString] = now
            UserDefaults.standard.set(tried, forKey: Self.postProcessTriedKey)
            let main = URL(fileURLWithPath: recording.audioPath)
            _ = await RecordModel.finishPostProcessing(
                container: self, recording: recording, mainURL: main,
                wasMeeting: AudioCompressor.sidecarURL(for: main, kind: "mic") != nil)
        }
    }

    // MARK: - Auto-title

    /// Recordings of the last week that still carry a default title and have
    /// a transcript, with no run of their own coming: the title their run
    /// should have set when the text engine failed (e.g. GPU calls that
    /// time out under a training job, silently).
    @MainActor
    private func retitleMissed() async {
        let weekAgo = Int64(Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970 * 1000)
        let pending = Set(repository.pendingTasks().map(\.recordingId))
        // One try each: a title that keeps failing must not load the text
        // engine at every launch for a week. Tries older than the window go.
        let triedKey = "autoTitle.catchUpTried"
        var tried = (UserDefaults.standard.dictionary(forKey: triedKey) as? [String: Int64] ?? [:])
            .filter { $0.value >= weekAgo }
        let missed = ((try? repository.all()) ?? []).filter {
            $0.createdAtMillis >= weekAgo && TranscriptionJobManager.isUnnamed($0.title, appTitle: $0.appTitle) && !$0.segments.isEmpty
                && !jobManager.isActive($0.id) && !pending.contains($0.id)
                && $0.folder?.isDictation != true && tried[$0.id.uuidString] == nil
        }
        defer { UserDefaults.standard.set(tried, forKey: triedKey) }
        guard !missed.isEmpty else { return }
        AppLog.info("app", "naming \(missed.count) recording(s) whose run ended without a title")
        for recording in missed {
            // Each title takes seconds to minutes: by the time this one's turn
            // comes, the user may have renamed or deleted it, or re-run it
            // (whose own run titles it). generateAutoTitle only guards the
            // title against changes during its own await.
            guard !recording.isDeleted, recording.modelContext != nil,
                  TranscriptionJobManager.isUnnamed(recording.title, appTitle: recording.appTitle),
                  !jobManager.isActive(recording.id) else { continue }
            // Noted before the await: a try that never returns counts too.
            tried[recording.id.uuidString] = Int64(Date().timeIntervalSince1970 * 1000)
            UserDefaults.standard.set(tried, forKey: triedKey)
            await generateAutoTitle(for: recording, segments: recording.segments)
        }
    }

    @MainActor
    private func generateAutoTitle(for recording: Recording, segments: [Segment]) async {
        // Spawned as its own task after the run: the recording (and its
        // segments, by cascade) can already be gone by the time this starts.
        guard !recording.isDeleted, recording.modelContext != nil else { return }
        guard let sample = AutoTitle.sample(segments.map { (start: $0.startSeconds, text: $0.text) }) else {
            AppLog.info("app", "auto-title skipped — too little text")
            return
        }
        // Captured before the (possibly model-loading) await: a title the
        // user types while the model thinks must win over the generated one.
        // `appTitle` too: saving the title unchanged in Rename keeps it.
        let titleBefore = recording.title, appTitleBefore = recording.appTitle

        // Titles are text generation — run on the configured text engine.
        let kind = uiPrefs.textEngine.supportsTextGeneration ? uiPrefs.textEngine : .localText
        let backend = backendFactory.backend(for: kind)
        do {
            if !(await backend.isReady) {
                try await backend.load(modelPath: nil)
            }
            let title = try await backend.generateText(
                systemInstruction: AutoTitle.systemPrompt,
                userMessage: AutoTitle.userMessage(excerpts: sample),
                maxTokens: AutoTitle.maxOutputTokens
            )
            // The recording may have been deleted while the engine loaded
            // and generated — writing into a deleted model is a SwiftData
            // crash (same guard as JobManager's), and so is the backup
            // rewrite below reading one.
            guard !recording.isDeleted, recording.modelContext != nil else { return }
            guard recording.title == titleBefore, recording.appTitle == appTitleBefore else {
                AppLog.info("app", "auto-title skipped — the title changed while it was generated")
                return
            }
            if let trimmed = AutoTitle.clean(title) {
                recording.title = trimmed
                recording.appTitle = trimmed
                try? recording.modelContext?.save()
                // The run's own backup fired before the title landed —
                // refresh it so recording.json carries the real title.
                BackupService.backupRecording(recording)
                AppLog.info("app", "auto-title: \(trimmed)")
            } else {
                AppLog.warn("app", "auto-title: the text engine's answer was not a usable title")
            }
        } catch {
            // Best-effort, but never silent: a quiet failure here leaves
            // meetings unnamed with nothing in the log.
            AppLog.warn("app", "auto-title failed: \(error.localizedDescription)")
        }
    }

    func requestNewRecording() {
        pendingNewRecording = true
        newRecordingRequested &+= 1
    }

    /// "Continue recording" on the launch question.
    func requestContinuation(_ r: InterruptedRecording) {
        interruptedRecording = nil
        pendingContinuation = r
        requestNewRecording()
    }

    @MainActor
    func requestDeleteRecording() {
        // ⌘⌫ is a menu key equivalent, so it reaches the menu before the
        // focused text field: typing in search, a title or a note and
        // pressing ⌘⌫ would ask to delete the recording instead of deleting to
        // the start of the line. Typed while text has focus, the keystroke
        // goes back to the text; the menu item clicked still deletes.
        if NSApp.currentEvent?.type == .keyDown,
           NSApp.keyWindow?.firstResponder is NSText {
            NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
            return
        }
        deleteRecordingRequested &+= 1
    }

    func requestSettingsPane() {
        settingsPaneRequested &+= 1
        settingsPanePending = true
    }

    func requestDictatePane() {
        dictatePaneRequested &+= 1
    }

    func requestModelsPane() {
        pendingModelsScroll = true
        modelsPaneRequested &+= 1
    }

    /// Bumped when a request typed in Settings is about the meetings: the
    /// Library opens with Ask and the request sent (`askPending`, consumed
    /// by LibraryView, which may be built after the bump).
    private(set) var libraryAskRequested = 0
    var askPending = false

    func requestLibraryAsk(_ request: String) {
        meetingAsk.question = request
        meetingAsk.opened = nil
        meetingAsk.isOpen = true
        askPending = true
        libraryAskRequested &+= 1
    }

    func requestPeoplePane(person: UUID? = nil) {
        pendingPerson = person
        peoplePaneRequested &+= 1
    }

    // MARK: - Updates

    /// Why the app can't quit for an update right now, if anything.
    @MainActor
    func updateBlocker() -> String? {
        switch recorder.state {
        case .recording, .paused: return String(localized: "A recording is in progress. Stop it, then update.")
        default: break
        }
        if meetingRecorder.isRunning { return String(localized: "A meeting is being recorded. Stop it, then update.") }
        switch dictation.phase {
        case .listening, .transcribing, .inserting: return String(localized: "Dictation is running. Let it finish, then update.")
        default: break
        }
        // Quitting would ask about the call, and a cancelled quit would leave
        // the update stuck at "relaunching" for the rest of the session.
        if VirtualMicrophone.shared.isInUseByCall {
            return String(localized: "A call is using the Transcriberr Microphone. End the call, then update.")
        }
        return nil
    }

    /// The Update button, wherever it sits. Recording or dictating blocks
    /// it; a running transcription asks first, since it restarts from the
    /// beginning after the relaunch.
    @MainActor
    func installUpdate(_ release: UpdateChecker.Release) {
        if let why = updateBlocker() {
            let alert = NSAlert()
            alert.messageText = String(localized: "Not now", comment: "Alert title: the update cannot start right now")
            alert.informativeText = why
            alert.runModal()
            return
        }
        if !jobManager.isIdle {
            let alert = NSAlert()
            alert.messageText = String(localized: "A transcription is running")
            alert.informativeText = String(localized: "Transcriberr quits to update, and the transcription starts again after it reopens.")
            alert.addButton(withTitle: String(localized: "Update Now"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let updates = self.updates
        let blocker: @MainActor @Sendable () -> String? = { [weak self] in self?.updateBlocker() }
        Task {
            await updates.installer.install(release, currentVersion: updates.currentVersion, blocker: blocker)
        }
    }

}

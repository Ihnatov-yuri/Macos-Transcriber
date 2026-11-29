import XCTest
import AVFoundation
import SwiftData
import Carbon
@testable import Transcriberr

/// 5.10.3 hardening: edge cases predicted by a read of the whole app, each
/// pinned to the behaviour that now handles it.
@MainActor
final class HardeningTests: XCTestCase {
    var scratch: URL!
    var backupRoot: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("hard-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        backupRoot = FileManager.default.temporaryDirectory.appendingPathComponent("hard-backups-\(UUID().uuidString.prefix(6))")
        setenv("TRANSCRIBERR_BACKUP_ROOT", backupRoot.path, 1)
    }

    override func tearDown() async throws {
        BackupService.flush()
        unsetenv("TRANSCRIBERR_BACKUP_ROOT")
        try? FileManager.default.removeItem(at: backupRoot)
        try? FileManager.default.removeItem(at: scratch)
    }

    private func makeWav(_ name: String, seconds: Double) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for i in 0..<Int(frames) { buf.floatChannelData![0][i] = sin(Float(i) * 0.05) * 0.2 }
        try f.write(from: buf)
        return url
    }

    // MARK: Compression is written under a hidden name

    func testCompressionNeverLeavesAFileUnderTheFinalNameOnTheWay() async throws {
        let wav = try makeWav("meeting.wav", seconds: 2)
        let m4a = try await AudioCompressor.compressAndReplace(wav)
        XCTAssertEqual(m4a.lastPathComponent, "meeting.m4a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: AudioCompressor.partialURL(for: m4a).path),
                       "the hidden transcode is renamed, not copied")
        XCTAssertTrue(AudioCompressor.partialURL(for: m4a).lastPathComponent.hasPrefix("."), "hidden from the folder")
    }

    func testAFailedCompressionLeavesNoPartialFileAndNoM4A() async throws {
        let empty = try makeWav("empty.wav", seconds: 0)
        _ = try? await AudioCompressor.compressAndReplace(empty)
        let m4a = scratch.appendingPathComponent("empty.m4a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: m4a.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AudioCompressor.partialURL(for: m4a).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: empty.path), "the original stays")
    }

    // MARK: A Whisper download cut short is not "installed"

    func testAWhisperFolderNeedsEveryPartsWeights() throws {
        let parts = ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc"]
        var files = Set<String>()
        let folder = URL(fileURLWithPath: "/m/openai_whisper-small")
        func exists(_ p: String) -> Bool { files.contains(p) }
        // The decoder's folder exists after its first small file, weights pending.
        for part in parts {
            for f in ["model.mil", "coremldata.bin"] { files.insert(folder.appendingPathComponent(part).appendingPathComponent(f).path) }
        }
        XCTAssertFalse(WhisperModel.isComplete(folder, fileExists: exists))
        for part in parts.dropLast() {
            files.insert(folder.appendingPathComponent(part).appendingPathComponent("weights/weight.bin").path)
        }
        XCTAssertFalse(WhisperModel.isComplete(folder, fileExists: exists), "the decoder's weights are still missing")
        files.insert(folder.appendingPathComponent("TextDecoder.mlmodelc/weights/weight.bin").path)
        XCTAssertTrue(WhisperModel.isComplete(folder, fileExists: exists))
    }

    // MARK: The meeting watchdog

    func testTheRebuildBudgetComesBackAfterAMinuteOfAudio() {
        var s = MeetingRecorder.StallState()
        var frames: Int64 = 0
        var last: Int64 = -1
        func tick(_ moving: Bool) -> Bool {
            if moving { frames += 100 }
            defer { last = frames }
            return MeetingRecorder.stallStep(frames: frames, last: last, paused: false, state: &s)
        }
        var rebuilds = 0
        // Three stalls, far apart, each with a long healthy stretch between.
        for _ in 0..<5 {
            for _ in 0..<(MeetingRecorder.healthySeconds + 1) { _ = tick(true) }
            for _ in 0..<MeetingRecorder.stallSeconds where tick(false) { rebuilds += 1 }
        }
        XCTAssertEqual(rebuilds, 5, "unrelated stalls across a long meeting each get a rebuild")
        XCTAssertFalse(s.gaveUp)
    }

    func testAGraphThatKeepsDyingIsReportedOnceTheBudgetIsSpent() {
        var s = MeetingRecorder.StallState()
        var frames: Int64 = 0
        for _ in 0..<(MeetingRecorder.maxStallRebuilds + 1) {
            _ = MeetingRecorder.stallStep(frames: frames + 100, last: frames, paused: false, state: &s)
            frames += 100
            for _ in 0..<MeetingRecorder.stallSeconds {
                _ = MeetingRecorder.stallStep(frames: frames, last: frames, paused: false, state: &s)
            }
        }
        XCTAssertTrue(s.gaveUp, "no rebuild left: the user is told instead of the screen staying on RECORDING")
        _ = MeetingRecorder.stallStep(frames: frames + 100, last: frames, paused: false, state: &s)
        XCTAssertFalse(s.gaveUp, "audio back: nothing to report")
    }

    // MARK: The mute log is kept while the meeting records

    func testTheMuteCheckpointClosesOpenStretchesAtNow() {
        XCTAssertNil(MeetingRecorder.muteSnapshot(muted: [], off: [], muteOpenAt: nil, offOpenAt: nil, now: 30))
        let log = MeetingRecorder.muteSnapshot(muted: [[1, 4]], off: [], muteOpenAt: 10, offOpenAt: 12, now: 30)
        XCTAssertEqual(log?.muted, [[1, 4], [10, 30]])
        XCTAssertEqual(log?.off, [[12, 30]])
        XCTAssertEqual(log?.mode, .follow)
    }

    func testCheckpointedMuteLogSurvivesAsTheSidecarACrashLeaves() throws {
        let main = scratch.appendingPathComponent("meeting_1.wav")
        let log = try XCTUnwrap(MeetingRecorder.muteSnapshot(muted: [], off: [], muteOpenAt: 5, offOpenAt: nil, now: 15))
        MicMute.save(log, forMain: main)
        XCTAssertEqual(MicMute.load(forMain: main)?.muted, [[5, 15]])
    }

    // MARK: Quitting while recording, low disk

    func testARecordingStartingStoppingOrOpenHoldsTheQuit() {
        XCTAssertFalse(RecordModel.holdsRecording(.idle, starting: false, stopping: false))
        XCTAssertFalse(RecordModel.holdsRecording(.finished(URL(fileURLWithPath: "/x.wav")), starting: false, stopping: false))
        XCTAssertTrue(RecordModel.holdsRecording(.recording, starting: false, stopping: false))
        XCTAssertTrue(RecordModel.holdsRecording(.paused, starting: false, stopping: false))
        XCTAssertTrue(RecordModel.holdsRecording(.idle, starting: true, stopping: false))
        XCTAssertTrue(RecordModel.holdsRecording(.finished(URL(fileURLWithPath: "/x.wav")), starting: false, stopping: true),
                      "a stop still saving the row must not be cut short")
    }

    func testLowDiskSpaceIsSaidAtTheStart() {
        XCTAssertNil(RecordModel.lowSpaceNotice(freeBytes: nil))
        XCTAssertNil(RecordModel.lowSpaceNotice(freeBytes: 50_000_000_000))
        XCTAssertNotNil(RecordModel.lowSpaceNotice(freeBytes: 500_000_000))
        XCTAssertNotNil(RecordModel.lowSpaceNotice(freeBytes: -1), "a negative reading never traps the formatter")
        XCTAssertNotNil(RecordModel.freeBytes(at: FileManager.default.temporaryDirectory))
    }

    func testTheRecordModelIsOnePerApp() {
        let container = AppContainer()
        XCTAssertNil(container.activeRecordModel)
        let first = container.recordModel
        XCTAssertTrue(container.recordModel === first, "a reopened window gets the model of the running recording")
        XCTAssertTrue(container.activeRecordModel === first)
    }

    func testAReplacedFileCarriesOnPlayingFromWhereItWas() async throws {
        let player = AudioPlayerController()
        let a = try makeWav("a.wav", seconds: 4)
        player.load(url: a)
        for _ in 0..<40 where player.duration == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        player.load(url: a, startAt: 2, resumePlaying: true)
        XCTAssertFalse(player.isPlaying, "the seek lands first")
        for _ in 0..<60 where !player.isPlaying { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThanOrEqual(player.currentTime, 1.9, "not back at 0:00")
        player.pause()
    }

    // MARK: Export with audio needs the audio

    func testExportWithAudioRefusesWhenTheAudioIsMissing() throws {
        let schema = Schema(TranscriberrSchema.models)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let repo = RecordingRepository(context: container.mainContext)
        let rec = Recording(title: "Gone", audioPath: scratch.appendingPathComponent("gone.m4a").path, durationSeconds: 1)
        try repo.save(rec)
        let presets = PresetStore(defaults: UserDefaults(suiteName: "hard-\(UUID().uuidString)")!)
        let out = scratch.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        XCTAssertThrowsError(try RecordingFolderExporter.export(rec, presets: presets, to: out, includeAudio: true))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [], "nothing half-written")
        XCTAssertNoThrow(try RecordingFolderExporter.export(rec, presets: presets, to: out, includeAudio: false))
    }

    // MARK: Merge copies the transcript before compressing

    func testMergeHasItsTranscriptWhenTheCompressionRuns() async throws {
        let schema = Schema(TranscriberrSchema.models)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let tracker = AudioPostProcessTracker()
        let repo = RecordingRepository(context: container.mainContext, postProcessTracker: tracker)
        func rec(_ name: String, _ text: String) throws -> Recording {
            let r = Recording(title: name, audioPath: try makeWav("\(name).wav", seconds: 1).path, durationSeconds: 1)
            try repo.save(r)
            try repo.appendSegments([Segment(startSeconds: 0, endSeconds: 1, text: text)], to: r)
            return r
        }
        let a = try rec("a", "first"), b = try rec("b", "second")
        let merged = try await repo.merge(a, b)
        defer {
            let base = URL(fileURLWithPath: merged.audioPath).deletingPathExtension()
            for ext in ["wav", "m4a"] { try? FileManager.default.removeItem(at: base.appendingPathExtension(ext)) }
        }
        XCTAssertEqual(merged.segments.count, 2)
        XCTAssertEqual(URL(fileURLWithPath: merged.audioPath).pathExtension, "m4a")
    }

    // MARK: Resumed runs and their missing post-processing

    func testOnlyAnUnprocessedRecordingGetsItsStopWorkOnResume() {
        XCTAssertTrue(TranscriptionJobManager.needsPostProcessing(audioPath: "/r/meeting_1.wav"))
        XCTAssertTrue(TranscriptionJobManager.needsPostProcessing(audioPath: "/r/Recording_1.WAV"))
        XCTAssertFalse(TranscriptionJobManager.needsPostProcessing(audioPath: "/r/meeting_1.m4a"))
        XCTAssertFalse(TranscriptionJobManager.needsPostProcessing(audioPath: "/r/interview.wav"),
                       "an imported WAV is never compressed behind the user's back")
    }

    func testCompressingAnM4AMainLeavesItAlone() async throws {
        let wav = try makeWav("done.wav", seconds: 1)
        let m4a = try await AudioCompressor.compressAndReplace(wav)
        let again = await AudioCompressor.compressRecordingFiles(mainURL: m4a, includeSidecars: true)
        XCTAssertEqual(again, m4a)
        XCTAssertTrue(FileManager.default.fileExists(atPath: m4a.path), "the only copy of the audio survives")
    }

    func testPartialsLeftByAQuitAreRemovedAtLaunch() throws {
        let partial = scratch.appendingPathComponent(".partial-meeting_1.m4a")
        let keep = scratch.appendingPathComponent("meeting_1.wav")
        for f in [partial, keep] { FileManager.default.createFile(atPath: f.path, contents: Data("x".utf8)) }
        AudioCompressor.removeStalePartials(in: scratch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
    }

    // MARK: The knowledge base and the CLI

    func testASinceTooLargeIsRefusedInsteadOfKillingTheServer() {
        XCTAssertNil(KBService.parseSince("infd"))
        XCTAssertNil(KBService.parseSince("999999999999999d"))
        XCTAssertNil(KBService.parseSince("nand"))
        XCTAssertNotNil(KBService.parseSince("3650d"))
    }

    // MARK: Dictation: a late landing never ends a newer session

    func testANoticeBelongsToItsOwnSession() {
        XCTAssertFalse(DictationController.ownsPhase(passageSession: 3, currentSession: 4, phase: .transcribing),
                       "an earlier session's notice must not end the newer one's recognition")
        XCTAssertFalse(DictationController.ownsPhase(passageSession: 4, currentSession: 4, phase: .listening))
        XCTAssertTrue(DictationController.ownsPhase(passageSession: 4, currentSession: 4, phase: .inserting))
    }

    // MARK: Round two: what the first round left open

    func testALoadJoinsOnlyABuildOfTheSameModel() {
        XCTAssertTrue(WhisperBackend.joins(building: nil, want: "openai_whisper-large-v3"))
        XCTAssertTrue(WhisperBackend.joins(building: "openai_whisper-large-v3", want: "openai_whisper-large-v3"))
        XCTAssertFalse(WhisperBackend.joins(building: WhisperUKModel.id, want: "openai_whisper-large-v3"),
                       "a cancelled Ukrainian run's build must not serve an English run")
    }

    func testAResumedMeetingDraftGetsItsSuperRefinementBack() {
        XCTAssertTrue(TranscriptionJobManager.resumedDraftWantsRefinement(
            audioPath: "/r/meeting_1.wav", keepVisibleUntilDone: false, hasVersions: false, backend: .parakeet))
        XCTAssertFalse(TranscriptionJobManager.resumedDraftWantsRefinement(
            audioPath: "/r/meeting_1.wav", keepVisibleUntilDone: true, hasVersions: false, backend: .ensemble),
                       "the refinement itself resumes as it is")
        XCTAssertFalse(TranscriptionJobManager.resumedDraftWantsRefinement(
            audioPath: "/r/meeting_1.m4a", keepVisibleUntilDone: false, hasVersions: true, backend: .parakeet),
                       "a re-run of a finished meeting is not a Stop's draft")
        XCTAssertFalse(TranscriptionJobManager.resumedDraftWantsRefinement(
            audioPath: "/r/Recording_1.wav", keepVisibleUntilDone: false, hasVersions: false, backend: .parakeet))
        XCTAssertFalse(TranscriptionJobManager.resumedDraftWantsRefinement(
            audioPath: "/r/meeting_1.wav", keepVisibleUntilDone: false, hasVersions: false, backend: .ensemble))
    }

    func testOnlyAQuitMacOSSentIsAnsweredLater() {
        XCTAssertFalse(AppDelegate.isSystemQuit(nil), "⌘Q and the app's own quits")
        let quit = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
                                          targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                          transactionID: AETransactionID(kAnyTransactionID))
        XCTAssertTrue(AppDelegate.isSystemQuit(quit))
        let open = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenDocuments),
                                          targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                          transactionID: AETransactionID(kAnyTransactionID))
        XCTAssertFalse(AppDelegate.isSystemQuit(open))
    }

    func testARecordingAQuitLeftUncompressedIsFinishedOnce() throws {
        let wav = try makeWav("meeting_9.wav", seconds: 1).path
        let now = Int64(Date().timeIntervalSince1970 * 1000), since = now - 1_000
        func owes(_ path: String = wav, created: Int64 = now, dictation: Bool = false, queued: Bool = false, tried: Bool = false) -> Bool {
            AppContainer.owesPostProcessing(audioPath: path, createdAtMillis: created, since: since,
                                            isDictation: dictation, queued: queued, tried: tried)
        }
        XCTAssertTrue(owes())
        XCTAssertFalse(owes(created: since - 1), "older recordings are left as they are")
        XCTAssertFalse(owes(dictation: true))
        XCTAssertFalse(owes(queued: true), "a queued run does it after reading the file")
        XCTAssertFalse(owes(tried: true), "one try: a failing compression is not redone at every launch")
        XCTAssertFalse(owes(scratch.appendingPathComponent("meeting_gone.wav").path))
    }

    func testModelInstallsOfOneFolderTakeTurns() async {
        let gate = InstallGate()
        try? await gate.acquire("m")
        let second = Task { try? await gate.acquire("m"); return Date() }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let released = Date()
        await gate.release("m")
        let got = await second.value
        XCTAssertGreaterThanOrEqual(got, released, "the second install starts only after the first")
        let busyAfterHandOver = await gate.isBusy("m")
        XCTAssertTrue(busyAfterHandOver)
        await gate.release("m")
        let busyAtEnd = await gate.isBusy("m")
        XCTAssertFalse(busyAtEnd)
        try? await gate.acquire("other")   // another folder never waits
        await gate.release("other")
    }

    func testAWaitingInstallCanBeCancelled() async throws {
        let gate = InstallGate()
        try await gate.acquire("m")
        let waiting = Task { try await gate.acquire("m") }
        try await Task.sleep(nanoseconds: 50_000_000)
        waiting.cancel()
        do {
            try await waiting.value
            XCTFail("a cancelled wait must not get the folder")
        } catch is CancellationError {}
        await gate.release("m")
        let busy = await gate.isBusy("m")
        XCTAssertFalse(busy, "the cancelled waiter left the queue: nobody holds the folder")
    }
}

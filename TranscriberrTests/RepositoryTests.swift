import XCTest
import SwiftData
import AVFoundation
@testable import Transcriberr

/// The "button press" layer: every destructive UI action routes through the
/// repository — these tests exercise them against an in-memory store.
@MainActor
final class RepositoryTests: XCTestCase {
    var container: ModelContainer!
    var repo: RecordingRepository!
    var tempFiles: [URL] = []

    var backupRoot: URL!

    override func setUp() async throws {
        let schema = Schema(TranscriberrSchema.models)
        container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        repo = RecordingRepository(context: container.mainContext)
        // Redirect BackupService off the user's real ~/Documents/Transcriberr
        // Backups — every repository write triggers a real disk write, and
        // backups are never pruned, so unguarded tests would leave junk there
        // forever.
        backupRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcriberr-test-backups-\(UUID().uuidString.prefix(6))")
        setenv("TRANSCRIBERR_BACKUP_ROOT", backupRoot.path, 1)
    }

    override func tearDown() async throws {
        // Backup writes are queued off the calling thread now — let them land
        // before the root is removed, or one lands after and leaves the
        // directory behind.
        BackupService.flush()
        for f in tempFiles { try? FileManager.default.removeItem(at: f) }
        tempFiles = []
        unsetenv("TRANSCRIBERR_BACKUP_ROOT")
        try? FileManager.default.removeItem(at: backupRoot)
    }

    private func makeWav(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_\(UUID().uuidString.prefix(6)).wav")
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                channels: 1, interleaved: false)!
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings,
                                commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for i in 0..<Int(frames) { buf.floatChannelData![0][i] = sin(Float(i) * 0.1) * 0.1 }
        try f.write(from: buf)
        tempFiles.append(url)
        return url
    }

    /// Writes a `<base>.<suffix>` sidecar (e.g. "mic.wav", "sys.wav") next to
    /// an already-created main audio file, so split()'s sidecar-cutting path
    /// (otherwise unreachable — `AudioCompressor.sidecarURL` returns nil
    /// without one) actually runs in a test.
    private func makeSidecarWav(seconds: Double, suffix: String, of mainURL: URL) throws {
        let url = mainURL.deletingPathExtension().appendingPathExtension(suffix)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                channels: 1, interleaved: false)!
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings,
                                commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for i in 0..<Int(frames) { buf.floatChannelData![0][i] = sin(Float(i) * 0.07) * 0.1 }
        try f.write(from: buf)
        tempFiles.append(url)
    }

    private func makeRecording(title: String, seconds: Double,
                               segs: [(Double, Double, String, String?, String?)]) throws -> Recording {
        let wav = try makeWav(seconds: seconds)
        let rec = Recording(title: title, audioPath: wav.path, durationSeconds: seconds)
        try repo.save(rec)
        let segments = segs.map {
            Segment(startSeconds: $0.0, endSeconds: $0.1, text: $0.2, speaker: $0.3, speakerName: $0.4)
        }
        try repo.appendSegments(segments, to: rec)
        return rec
    }

    // MARK: - Speaker rename + merge (chip actions)

    func testSetSpeakerNamePersistsToMapAndSegments() throws {
        let rec = try makeRecording(title: "t", seconds: 1,
            segs: [(0, 1, "hello", "SPEAKER_01", nil)])
        try repo.setSpeakerName("Lana", for: "SPEAKER_01", in: rec)
        XCTAssertEqual(rec.segments.first?.speakerName, "Lana")
        XCTAssertEqual(repo.storedSpeakerNames(rec)["SPEAKER_01"], "Lana")
    }

    func testMergeSpeakersRelabelsAndCleansMap() throws {
        let rec = try makeRecording(title: "t", seconds: 1, segs: [
            (0, 1, "a", "SPEAKER_01", "Kees"),
            (1, 2, "b", "SPEAKER_02", nil),
        ])
        try repo.setSpeakerName("Kees", for: "SPEAKER_01", in: rec)
        try repo.mergeSpeakers("SPEAKER_02", into: "SPEAKER_01", in: rec)
        XCTAssertTrue(rec.segments.allSatisfy { $0.speaker == "SPEAKER_01" })
        XCTAssertTrue(rec.segments.allSatisfy { $0.speakerName == "Kees" })
        XCTAssertNil(repo.storedSpeakerNames(rec)["SPEAKER_02"])
    }

    /// The merge menu is offered in BOTH directions, so the named speaker is
    /// just as likely to be the source as the target.
    func testMergeSpeakersKeepsTheNameWhenTheTargetHasNone() throws {
        let rec = try makeRecording(title: "t", seconds: 1, segs: [
            (0, 1, "a", "SPEAKER_01", "Sarah"),
            (1, 2, "b", "SPEAKER_02", nil),
        ])
        try repo.setSpeakerName("Sarah", for: "SPEAKER_01", in: rec)
        // "Sarah → merge into the unnamed one": the name must survive.
        try repo.mergeSpeakers("SPEAKER_01", into: "SPEAKER_02", in: rec)
        XCTAssertTrue(rec.segments.allSatisfy { $0.speaker == "SPEAKER_02" })
        XCTAssertTrue(rec.segments.allSatisfy { $0.speakerName == "Sarah" },
                      "merging into an unnamed speaker must not erase the name")
        XCTAssertEqual(repo.storedSpeakerNames(rec)["SPEAKER_02"], "Sarah")
        XCTAssertNil(repo.storedSpeakerNames(rec)["SPEAKER_01"])
    }

    // MARK: - Versions (snapshot / restore buttons)

    /// Dedup is per RECORDING. Two recordings can legitimately hold the same
    /// transcript (the same audio imported twice, the same short phrase
    /// dictated twice) and each still needs its own version — that row is
    /// what `healEmptyTranscripts` restores from after an interrupted run.
    func testSnapshotDoesNotDedupAcrossRecordings() async throws {
        let a = try makeRecording(title: "a", seconds: 1, segs: [(0, 1, "same words", nil, nil)])
        let b = try makeRecording(title: "b", seconds: 1, segs: [(0, 1, "same words", nil, nil)])
        try repo.snapshotVersion(of: a, engineId: "e1", engineLabel: "E1")
        try await Task.sleep(nanoseconds: 100_000_000)
        try repo.snapshotVersion(of: b, engineId: "e1", engineLabel: "E1")
        XCTAssertEqual(a.versions.count, 1)
        XCTAssertEqual(b.versions.count, 1, "another recording's identical transcript is not a duplicate")
    }

    func testSnapshotDedupsAndRestores() async throws {
        let rec = try makeRecording(title: "t", seconds: 1,
            segs: [(0, 1, "original", "ME", "Yuri")])
        try repo.snapshotVersion(of: rec, engineId: "e1", engineLabel: "E1")
        // Two presses of a button are always separated by runloop turns —
        // same-tick re-entry is a harness artifact SwiftData can't promise
        // consistency for (its relationship/fetch views lag within a tick).
        try await Task.sleep(nanoseconds: 100_000_000)
        try repo.snapshotVersion(of: rec, engineId: "e1", engineLabel: "E1")   // dup
        XCTAssertEqual(rec.versions.count, 1, "identical snapshot must dedup")

        try repo.clearSegments(of: rec)
        try repo.appendSegments([Segment(startSeconds: 0, endSeconds: 1, text: "changed",
                                         speaker: nil, speakerName: nil)], to: rec)
        try repo.restoreVersion(rec.versions[0], to: rec)
        XCTAssertEqual(rec.segments.first?.text, "original")
        XCTAssertEqual(rec.segments.first?.speakerName, "Yuri")
    }

    /// 4.5.0: a hand edit made after the last run existed only in the live
    /// segments, and restoring an older version deleted it for good.
    func testRestoreKeepsHandEditsAsAVersion() async throws {
        let rec = try makeRecording(title: "t", seconds: 1,
            segs: [(0, 1, "engine text", "ME", "Yuri")])
        try repo.snapshotVersion(of: rec, engineId: "e1", engineLabel: "E1")
        try await Task.sleep(nanoseconds: 100_000_000)
        try repo.correctSegment(rec.segments[0], to: "hand-corrected text")

        try repo.restoreVersion(rec.versions.first { $0.engineId == "e1" }!, to: rec)
        XCTAssertEqual(rec.segments.first?.text, "engine text")
        let saved = rec.versions.first { $0.engineId == "manual-before-restore" }
        XCTAssertEqual(saved.map { repo.decodeVersion($0).map(\.text) }, ["hand-corrected text"])
        XCTAssertEqual(saved?.engineLabel, "Before restore")

        // Restoring again with nothing edited adds no copy of the same text.
        try await Task.sleep(nanoseconds: 100_000_000)
        try repo.restoreVersion(rec.versions.first { $0.engineId == "e1" }!, to: rec)
        XCTAssertEqual(rec.versions.count, 2)
    }

    func testCorrectSegmentSavesAndSkipsNoOps() throws {
        let rec = try makeRecording(title: "t", seconds: 1,
            segs: [(0, 1, "teh cat", nil, nil)])
        let seg = rec.segments[0]
        XCTAssertFalse(try repo.correctSegment(seg, to: "teh cat"))
        XCTAssertTrue(try repo.correctSegment(seg, to: "the cat"))
        XCTAssertFalse(container.mainContext.hasChanges, "the correction is saved, not left pending")
        XCTAssertEqual(try repo.get(id: rec.id)?.segments.first?.text, "the cat")
    }

    /// Carrying on after a crash: the joined recording gets the plain title
    /// and the two parts leave the Library, queued runs included.
    func testAdoptJoinRetitlesAndRemovesTheParts() throws {
        let earlier = try makeRecording(title: "Recovered meeting", seconds: 2, segs: [])
        let later = try makeRecording(title: "Meeting 21:30", seconds: 2, segs: [])
        let joined = try makeRecording(title: "Recovered meeting + Meeting 21:30", seconds: 4, segs: [])
        repo.savePendingTask(for: later, params: .init(file: URL(fileURLWithPath: later.audioPath), backend: .parakeet,
                                                       modelDirectory: nil, languages: [], translateTo: nil))
        try repo.adoptJoin(joined, title: "Meeting 15/11/2026, 21:05", replacing: [earlier, later])
        XCTAssertEqual(try repo.all().map(\.id), [joined.id])
        XCTAssertEqual(joined.title, "Meeting 15/11/2026, 21:05")
        XCTAssertTrue(repo.pendingTasks().isEmpty)
        XCTAssertFalse(container.mainContext.hasChanges)
    }

    /// One correction, every line: the edited line is left alone, lines
    /// without the words are untouched, and the whole change is one save.
    func testCorrectEverywhereChangesOtherLinesOnly() throws {
        let rec = try makeRecording(title: "t", seconds: 4, segs: [
            (0, 1, "Bel post en el morgen.", nil, nil),
            (1, 2, "Post en el belde terug.", nil, nil),
            (2, 3, "Geen pakket vandaag.", nil, nil),
            (3, 4, "Weer post en el, en postenel.", nil, nil),
        ])
        let ordered = rec.segments.sorted { $0.startSeconds < $1.startSeconds }
        XCTAssertTrue(try repo.correctSegment(ordered[0], to: "Bel PostNL morgen."))
        let change = try XCTUnwrap(TranscriptCorrection.change(from: "Bel post en el morgen.", to: "Bel PostNL morgen."))
        XCTAssertEqual(repo.linesToCorrect(change, in: rec, except: ordered[0].id).count, 2)
        let changed = try repo.correctEverywhere(change, in: rec, except: ordered[0].id)
        XCTAssertEqual(changed.map(\.before), ["Post en el belde terug.", "Weer post en el, en postenel."])
        XCTAssertFalse(container.mainContext.hasChanges)
        XCTAssertEqual(ordered.map(\.text), ["Bel PostNL morgen.", "PostNL belde terug.",
                                             "Geen pakket vandaag.", "Weer PostNL, en postenel."])
    }

    /// PostProcessor now writes through replaceOutput, so it must leave one
    /// output per preset in the relationship, not only in the store.
    func testReplaceOutputLeavesOneDocPerPreset() throws {
        let rec = try makeRecording(title: "t", seconds: 1, segs: [(0, 1, "x", nil, nil)])
        try repo.replaceOutput(OutputDoc(presetId: "summary", title: "Summary", markdown: "first"), for: rec)
        try repo.replaceOutput(OutputDoc(presetId: "minutes", title: "Minutes", markdown: "m"), for: rec)
        try repo.replaceOutput(OutputDoc(presetId: "summary", title: "Summary", markdown: "second"), for: rec)
        XCTAssertEqual(rec.outputs.filter { $0.presetId == "summary" }.map(\.markdown), ["second"])
        XCTAssertEqual(rec.outputs.count, 2)
        let stored = try container.mainContext.fetch(FetchDescriptor<OutputDoc>())
        XCTAssertEqual(stored.filter { $0.presetId == "summary" }.count, 1)
    }

    func testTestHostNeverOpensTheNamedStore() {
        let schema = Schema(TranscriberrSchema.models)
        XCTAssertTrue(AppContainer.storeConfiguration(schema: schema, testHost: true).isStoredInMemoryOnly)
        let app = AppContainer.storeConfiguration(schema: schema, testHost: false)
        XCTAssertFalse(app.isStoredInMemoryOnly)
        XCTAssertEqual(app.name, "Transcriberr")
        XCTAssertTrue(AppContainer.isTestHost)
    }

    // MARK: - Tagging one line (transcript menu)

    func testTagLineMovesOnlyThatLineToAnExistingSpeakerByName() throws {
        let rec = try makeRecording(title: "t", seconds: 3, segs: [
            (0, 1, "a", "S1", "Kate"), (1, 2, "b", "S1", "Kate"), (2, 3, "c", "S2", "Anna")])
        let line = rec.segments.sorted { $0.startSeconds < $1.startSeconds }[1]
        try repo.tagSegment(line, as: "anna", in: rec)
        XCTAssertEqual(line.speaker, "S2")
        XCTAssertEqual(line.speakerName, "Anna")
        XCTAssertEqual(rec.segments.filter { $0.speaker == "S1" }.count, 1, "the other Kate line stays")
    }

    func testTagLineWithANewNameMakesItsOwnSpeaker() throws {
        let rec = try makeRecording(title: "t", seconds: 3, segs: [
            (0, 1, "a", "S1", "Kate"), (1, 2, "b", nil, nil), (2, 3, "c", nil, nil)])
        let lines = rec.segments.sorted { $0.startSeconds < $1.startSeconds }
        try repo.tagSegment(lines[1], as: "Piet", in: rec)
        try repo.tagSegment(lines[2], as: "Piet", in: rec)
        XCTAssertEqual(lines[1].speaker, "TAGGED_1")
        XCTAssertEqual(lines[2].speaker, "TAGGED_1", "the same new name is the same speaker")
        XCTAssertEqual(repo.storedSpeakerNames(rec)["TAGGED_1"], "Piet")
        try repo.untagSegment(lines[2], in: rec)
        XCTAssertNil(lines[2].speaker)
        XCTAssertNil(lines[2].speakerName)
        XCTAssertThrowsError(try repo.tagSegment(lines[2], as: "  ", in: rec))
    }

    func testTagLineToSpeakerKeyTakesItsName() throws {
        let rec = try makeRecording(title: "t", seconds: 2, segs: [
            (0, 1, "a", "S1", "Kate"), (1, 2, "b", "S2", nil)])
        let line = rec.segments.first { $0.speaker == "S2" }!
        try repo.tagSegment(line, toSpeaker: "S1", in: rec)
        XCTAssertEqual(line.speaker, "S1")
        XCTAssertEqual(line.speakerName, "Kate")
    }

    /// 09:00 merged with 14:00, then split where they met: 14:00 again.
    func testSplitCountsTheSecondStartFromTheEnd() async throws {
        let rec = try makeRecording(title: "Meeting 26/10/2026, 09:00", seconds: 4, segs: [(0, 1, "a", "ME", "Yuri")])
        rec.startedAtMillis = 1_000_000
        rec.createdAtMillis = 9_000_000
        let (first, second) = try await repo.split(rec, atSeconds: 2.0)
        defer { tempFiles += tempFilesForSplitHalf(first) + tempFilesForSplitHalf(second) }
        XCTAssertEqual(first.startedAtMillis, 1_000_000)
        XCTAssertEqual(try XCTUnwrap(second.startedAtMillis), 8_998_000, accuracy: 100)
        // Not named yet, so a run may name each part.
        XCTAssertEqual(first.appTitle, first.title)
        XCTAssertEqual(second.appTitle, second.title)
    }

    // MARK: - Merge recordings (context-menu action)

    func testMergeRecordingsOffsetsRemapsAndNames() async throws {
        let a = try makeRecording(title: "A", seconds: 2, segs: [
            (0, 1, "hi", "ME", "Yuri"),
            (1, 2, "yo", "SPEAKER_00", "Len"),
        ])
        let b = try makeRecording(title: "B", seconds: 2, segs: [
            (0, 1, "hey", "ME", "Yuri"),
            (1, 2, "sup", "SPEAKER_00", "Lana"),
        ])
        a.startedAtMillis = 7_000
        let merged = try await repo.merge(a, b)
        XCTAssertEqual(merged.createdAtMillis, max(a.createdAtMillis, b.createdAtMillis))
        XCTAssertEqual(merged.startedAtMillis, 7_000, "the earlier part's start")
        defer { tempFiles.append(URL(fileURLWithPath: merged.audioPath)) }

        XCTAssertEqual(merged.segments.count, 4)
        XCTAssertEqual(merged.durationSeconds, 4, accuracy: 0.05)
        let sorted = merged.segments.sorted { $0.startSeconds < $1.startSeconds }
        // b's timeline shifted by a's length
        XCTAssertEqual(sorted[2].startSeconds, 2, accuracy: 0.05)
        // ME stays ME in both halves; b's SPEAKER_00 remapped past a's
        XCTAssertEqual(sorted[0].speaker, "ME")
        XCTAssertEqual(sorted[2].speaker, "ME")
        XCTAssertEqual(sorted[1].speaker, "SPEAKER_00")
        XCTAssertEqual(sorted[3].speaker, "SPEAKER_01")
        XCTAssertEqual(sorted[3].speakerName, "Lana")
        // name map persisted with remapped keys
        let map = repo.storedSpeakerNames(merged)
        XCTAssertEqual(map["SPEAKER_00"], "Len")
        XCTAssertEqual(map["SPEAKER_01"], "Lana")
        // originals untouched
        XCTAssertEqual(a.segments.count, 2)
        XCTAssertEqual(b.segments.count, 2)
    }

    func testMergeOrdersByCreationTimeNotClickOrder() async throws {
        let early = try makeRecording(title: "Early", seconds: 1, segs: [(0, 1, "first", nil, nil)])
        let late = try makeRecording(title: "Late", seconds: 1, segs: [(0, 1, "second", nil, nil)])
        early.createdAtMillis = 1_000
        late.createdAtMillis = 2_000

        // Merge initiated FROM the later recording — the earlier one must
        // still open the merged timeline.
        let merged = try await repo.merge(late, early)
        defer { tempFiles.append(URL(fileURLWithPath: merged.audioPath)) }
        XCTAssertEqual(merged.title, "Early + Late")
        let sorted = merged.segments.sorted { $0.startSeconds < $1.startSeconds }
        XCTAssertEqual(sorted.first?.text, "first")
        XCTAssertEqual(sorted.last?.text, "second")
        XCTAssertEqual(sorted.last!.startSeconds, 1, accuracy: 0.05)
    }

    func testMergeInheritsFolderFromSources() async throws {
        let folder = try repo.createFolder(named: "Work")
        let a = try makeRecording(title: "A", seconds: 1, segs: [(0, 1, "hi", nil, nil)])
        let b = try makeRecording(title: "B", seconds: 1, segs: [(0, 1, "yo", nil, nil)])
        try repo.move(a, to: folder)
        try repo.move(b, to: folder)

        let merged = try await repo.merge(a, b)
        defer { tempFiles.append(URL(fileURLWithPath: merged.audioPath)) }
        XCTAssertEqual(merged.folder?.id, folder.id,
                       "merging two recordings in a folder must file the result there")

        // a unfiled, b filed → b's folder wins as the only one present
        let c = try makeRecording(title: "C", seconds: 1, segs: [(0, 1, "ok", nil, nil)])
        let merged2 = try await repo.merge(c, b)
        defer { tempFiles.append(URL(fileURLWithPath: merged2.audioPath)) }
        XCTAssertEqual(merged2.folder?.id, folder.id)
    }

    func testMergeFilesIntoInitiatorsFolderWhenSourcesDisagree() async throws {
        let work = try repo.createFolder(named: "Work")
        let home = try repo.createFolder(named: "Home")
        let early = try makeRecording(title: "Early", seconds: 1, segs: [(0, 1, "first", nil, nil)])
        let late = try makeRecording(title: "Late", seconds: 1, segs: [(0, 1, "second", nil, nil)])
        early.createdAtMillis = 1_000
        late.createdAtMillis = 2_000
        try repo.move(early, to: home)
        try repo.move(late, to: work)

        // Initiated from the later recording: the chronological swap must
        // not hand the result to the earlier one's folder.
        let merged = try await repo.merge(late, early)
        defer { tempFiles.append(URL(fileURLWithPath: merged.audioPath)) }
        XCTAssertEqual(merged.folder?.id, work.id)
    }

    /// Every file a split half COULD have produced (main audio in either
    /// possible extension, mic/sys sidecars, me.json), for teardown.
    /// split() always writes to the real ~/Documents/Transcriberr/Recordings
    /// directory (there's no sandboxed test path), so tracking only the
    /// main audio file — as earlier split tests did — leaves the
    /// sidecars/me.json behind as permanent orphans in the user's real
    /// library folder. `tearDown`'s `try?` makes registering extensions
    /// that don't end up existing harmless.
    private func tempFilesForSplitHalf(_ recording: Recording) -> [URL] {
        let main = URL(fileURLWithPath: recording.audioPath)
        let base = main.deletingPathExtension()
        return [main] + ["wav", "m4a", "mic.wav", "mic.m4a", "sys.wav", "sys.m4a", "me.json"]
            .map { base.appendingPathExtension($0) }
    }

    // MARK: - Split recording (inverse of merge, "cut in two" action)

    /// Split and merge wrote whole recordings on the main thread: a frozen
    /// window for seconds on a long meeting.
    func testSplitAndMergeWriteTheirAudioOffTheMainThread() async throws {
        let seen = WriteLog()
        RecordingRepository.audioWriteProbe = { seen.add($0) }
        defer { RecordingRepository.audioWriteProbe = nil }
        let a = try makeRecording(title: "A", seconds: 4, segs: [(0, 1, "a", "ME", "Yuri"), (3, 4, "d", "ME", "Yuri")])
        let b = try makeRecording(title: "B", seconds: 4, segs: [(0, 1, "b", "ME", "Yuri")])
        let (first, second) = try await repo.split(a, atSeconds: 2.0)
        let merged = try await repo.merge(first, b)
        tempFiles += tempFilesForSplitHalf(first) + tempFilesForSplitHalf(second) + tempFilesForSplitHalf(merged)
        XCTAssertGreaterThanOrEqual(seen.all.count, 3, "two halves and the merged file")
        XCTAssertFalse(seen.all.contains(true), "an audio file was written on the main thread")
    }

    /// An archived meeting split in two stays archived; a merge is archived
    /// only when both sources were.
    func testSplitAndMergeKeepTheArchive() async throws {
        let a = try makeRecording(title: "A", seconds: 4, segs: [(0, 1, "a", "ME", "Yuri"), (3, 4, "d", "ME", "Yuri")])
        let b = try makeRecording(title: "B", seconds: 4, segs: [(0, 1, "b", "ME", "Yuri")])
        try repo.archive([a])
        let (first, second) = try await repo.split(a, atSeconds: 2.0)
        tempFiles += tempFilesForSplitHalf(first) + tempFilesForSplitHalf(second)
        XCTAssertTrue(first.isArchived && second.isArchived, "both halves stay in the Archive")

        let one = try await repo.merge(first, b)                // b is in the Library
        tempFiles += tempFilesForSplitHalf(one)
        XCTAssertFalse(one.isArchived, "one source from the Library brings the result back")

        try repo.archive([b])
        let both = try await repo.merge(second, b)              // both archived
        tempFiles += tempFilesForSplitHalf(both)
        XCTAssertTrue(both.isArchived)
    }

    private final class WriteLog: @unchecked Sendable {
        private let lock = NSLock(); private var onMain: [Bool] = []
        func add(_ v: Bool) { lock.lock(); onMain.append(v); lock.unlock() }
        var all: [Bool] { lock.lock(); defer { lock.unlock() }; return onMain }
    }

    func testSplitProducesTwoRecordingsAtMidpoint() async throws {
        let rec = try makeRecording(title: "Meeting", seconds: 4, segs: [
            (0, 1, "a", "ME", "Yuri"),
            (1, 2, "b", "SPEAKER_00", "Len"),
            (2, 3, "c", "ME", "Yuri"),
            (3, 4, "d", "SPEAKER_00", "Len"),
        ])
        // Recovered after a crash, say: the start is known, whatever the row's date.
        rec.startedAtMillis = 1_000_000
        rec.createdAtMillis = 1_000_000
        let (first, second) = try await repo.split(rec, atSeconds: 2.0)
        defer {
            tempFiles += tempFilesForSplitHalf(first)
            tempFiles += tempFilesForSplitHalf(second)
        }

        XCTAssertEqual(first.title, "Meeting (1)")
        XCTAssertEqual(first.startedAtMillis, 1_000_000)
        XCTAssertEqual(second.startedAtMillis, 1_002_000)
        XCTAssertEqual(second.title, "Meeting (2)")
        XCTAssertEqual(first.durationSeconds, 2, accuracy: 0.05)
        XCTAssertEqual(second.durationSeconds, 2, accuracy: 0.05)
        // Parts keep the meeting's date, and the first ends before the second.
        XCTAssertEqual(second.createdAtMillis, rec.createdAtMillis)
        XCTAssertEqual(first.createdAtMillis, rec.createdAtMillis - 2000, accuracy: 100)

        XCTAssertEqual(first.segments.count, 2)
        XCTAssertEqual(second.segments.count, 2)
        let firstSorted = first.segments.sorted { $0.startSeconds < $1.startSeconds }
        let secondSorted = second.segments.sorted { $0.startSeconds < $1.startSeconds }
        XCTAssertEqual(firstSorted.map(\.text), ["a", "b"])
        XCTAssertEqual(secondSorted.map(\.text), ["c", "d"])
        // second's timeline is re-based to start at 0
        XCTAssertEqual(secondSorted[0].startSeconds, 0, accuracy: 0.05)
        XCTAssertEqual(secondSorted[1].startSeconds, 1, accuracy: 0.05)
        // speaker keys carry over as-is — no remap needed, unlike merge
        // (both halves share the same source timeline).
        XCTAssertEqual(secondSorted[0].speaker, "ME")
        XCTAssertEqual(secondSorted[0].speakerName, "Yuri")

        // source is untouched
        XCTAssertEqual(rec.segments.count, 4)

        // "(1)" ended first: merging the parts back keeps them in order.
        XCTAssertLessThan(first.createdAtMillis, second.createdAtMillis)
    }

    func testSplitPreservesSegmentLanguageAndRunSettings() async throws {
        let rec = try makeRecording(title: "Meeting", seconds: 4, segs: [
            (0, 2, "hallo", "ME", "Yuri"),
            (2, 4, "hi", "SPEAKER_00", "Len"),
        ])
        // SwiftData relationship arrays aren't guaranteed to preserve
        // insertion order — target by content, not .first/.last, or this
        // flakes under a full-suite run interleaved with other tests.
        rec.segments.first { $0.text == "hallo" }?.language = "nl"
        rec.segments.first { $0.text == "hi" }?.language = "en"
        rec.runBackend = "whisper"
        rec.runLanguages = "nl,en"
        rec.runDiarize = true
        rec.runHybridDiarize = true
        rec.runExpectedSpeakers = 4
        rec.runSpeakersExact = true

        let (first, second) = try await repo.split(rec, atSeconds: 2.0)
        defer {
            tempFiles += tempFilesForSplitHalf(first)
            tempFiles += tempFilesForSplitHalf(second)
        }

        XCTAssertEqual(first.segments.first?.language, "nl")
        XCTAssertEqual(second.segments.first?.language, "en")

        for half in [first, second] {
            XCTAssertEqual(half.runBackend, "whisper")
            XCTAssertEqual(half.runLanguages, "nl,en")
            XCTAssertEqual(half.runDiarize, true)
            XCTAssertEqual(half.runHybridDiarize, true)
            XCTAssertEqual(half.runExpectedSpeakers, 4)
            XCTAssertEqual(half.runSpeakersExact, true)
        }
    }

    /// Splitting an ALREADY-compressed source (the normal case — every
    /// finished recording gets AAC-compressed shortly after it's saved) is
    /// the one that must avoid a second lossy re-encode; see
    /// RecordingRepository.split()'s "Best-effort quality upgrade" comment.
    /// This doesn't assert losslessness directly (proven separately against
    /// a real recording — a decode+recompress pass measured ~6% RMS
    /// distortion there, a bitstream trim measured 0%) — it confirms the
    /// lossless-trim code path integrates correctly and doesn't break the
    /// ordinary split contract when it's actually exercised.
    func testSplitOnAlreadyCompressedSource() async throws {
        let wav = try makeWav(seconds: 4)
        let compressed = try await AudioCompressor.compressAndReplace(wav)
        XCTAssertEqual(compressed.pathExtension, "m4a", "precondition: source must be compressed for this test to exercise the lossless-trim path")
        tempFiles.append(compressed)

        let rec = Recording(title: "Compressed", audioPath: compressed.path, durationSeconds: 4)
        try repo.save(rec)
        try repo.appendSegments([
            Segment(startSeconds: 0, endSeconds: 2, text: "before", speaker: nil, speakerName: nil),
            Segment(startSeconds: 2, endSeconds: 4, text: "after", speaker: nil, speakerName: nil),
        ], to: rec)

        let (first, second) = try await repo.split(rec, atSeconds: 2.0)
        defer {
            tempFiles += tempFilesForSplitHalf(first)
            tempFiles += tempFilesForSplitHalf(second)
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: first.audioPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.audioPath))
        XCTAssertEqual(first.durationSeconds, 2, accuracy: 0.1)
        XCTAssertEqual(second.durationSeconds, 2, accuracy: 0.1)
        XCTAssertEqual(first.segments.map(\.text), ["before"])
        XCTAssertEqual(second.segments.map(\.text), ["after"])
        // No stray scratch files left behind by the swap-in, in the actual
        // directory split() writes to (not the source's temp directory).
        let siblings = try FileManager.default.contentsOfDirectory(
            atPath: URL(fileURLWithPath: first.audioPath).deletingLastPathComponent().path)
        XCTAssertFalse(siblings.contains { $0.hasPrefix(".lossless-") })
    }

    func testSplitCutsSidecarTracksAndMeTimeline() async throws {
        let wav = try makeWav(seconds: 4)
        try makeSidecarWav(seconds: 4, suffix: "mic.wav", of: wav)
        try makeSidecarWav(seconds: 4, suffix: "sys.wav", of: wav)
        let meURL = wav.deletingPathExtension().appendingPathExtension("me.json")
        // [0,1] lands wholly before the cut; [1.5,2.5] straddles it;
        // [3,4] lands wholly after.
        let meIntervals: [[Double]] = [[0, 1], [1.5, 2.5], [3, 4]]
        try JSONEncoder().encode(meIntervals).write(to: meURL)
        tempFiles.append(meURL)

        let rec = Recording(title: "Meeting", audioPath: wav.path, durationSeconds: 4)
        try repo.save(rec)

        let (first, second) = try await repo.split(rec, atSeconds: 2.0)
        defer {
            tempFiles += tempFilesForSplitHalf(first)
            tempFiles += tempFilesForSplitHalf(second)
        }

        for kind in AudioCompressor.sidecarKinds {
            XCTAssertNotNil(AudioCompressor.sidecarURL(for: URL(fileURLWithPath: first.audioPath), kind: kind),
                            "first half must keep its \(kind) track")
            XCTAssertNotNil(AudioCompressor.sidecarURL(for: URL(fileURLWithPath: second.audioPath), kind: kind),
                            "second half must keep its \(kind) track")
        }

        func readMeIntervals(of r: Recording) -> [[Double]] {
            let url = URL(fileURLWithPath: r.audioPath).deletingPathExtension().appendingPathExtension("me.json")
            guard let d = try? Data(contentsOf: url) else { return [] }
            return (try? JSONDecoder().decode([[Double]].self, from: d)) ?? []
        }
        let firstMe = readMeIntervals(of: first).sorted { $0[0] < $1[0] }
        let secondMe = readMeIntervals(of: second).sorted { $0[0] < $1[0] }

        // [0,1] whole, plus the straddling interval clipped to [1.5,2].
        XCTAssertEqual(firstMe.count, 2)
        XCTAssertEqual(firstMe[0][0], 0, accuracy: 0.05)
        XCTAssertEqual(firstMe[0][1], 1, accuracy: 0.05)
        XCTAssertEqual(firstMe[1][0], 1.5, accuracy: 0.05)
        XCTAssertEqual(firstMe[1][1], 2.0, accuracy: 0.05)

        // the straddling interval's tail, clipped to [0,0.5], plus [3,4]
        // shifted to [1,2].
        XCTAssertEqual(secondMe.count, 2)
        XCTAssertEqual(secondMe[0][0], 0, accuracy: 0.05)
        XCTAssertEqual(secondMe[0][1], 0.5, accuracy: 0.05)
        XCTAssertEqual(secondMe[1][0], 1.0, accuracy: 0.05)
        XCTAssertEqual(secondMe[1][1], 2.0, accuracy: 0.05)
    }

    func testSplitAssignsStraddlingSegmentByMidpoint() async throws {
        let rec = try makeRecording(title: "T", seconds: 4, segs: [
            (0, 1.5, "before", nil, nil),
            (1.5, 2.5, "straddle", nil, nil),
            (2.5, 4, "after", nil, nil),
        ])
        let (first, second) = try await repo.split(rec, atSeconds: 2.0)
        defer {
            tempFiles += tempFilesForSplitHalf(first)
            tempFiles += tempFilesForSplitHalf(second)
        }
        // Text can't be sliced — the straddling segment's MIDPOINT (2.0)
        // lands on the second half whole, clamped to start at 0.
        XCTAssertEqual(first.segments.map(\.text), ["before"])
        XCTAssertEqual(Set(second.segments.map(\.text)), ["straddle", "after"])
        let straddle = try XCTUnwrap(second.segments.first { $0.text == "straddle" })
        XCTAssertEqual(straddle.startSeconds, 0, accuracy: 0.05)
        XCTAssertEqual(straddle.endSeconds, 0.5, accuracy: 0.05)
    }

    func testSplitRejectsPointNearEitherEdge() async throws {
        let rec = try makeRecording(title: "Short", seconds: 1, segs: [(0, 1, "hi", nil, nil)])
        do {
            _ = try await repo.split(rec, atSeconds: 0.9)
            XCTFail("a split point within 0.25s of either edge must be rejected")
        } catch RecordingRepository.SplitError.pointOutsideRecording {
            // expected — both halves must stay non-trivial
        } catch {
            XCTFail("expected SplitError.pointOutsideRecording, got \(error)")
        }
    }

    func testSplitInheritsFolderAndTags() async throws {
        let folder = try repo.createFolder(named: "Work")
        let rec = try makeRecording(title: "T", seconds: 2, segs: [(0, 1, "a", nil, nil), (1, 2, "b", nil, nil)])
        try repo.move(rec, to: folder)
        try repo.addTag(named: "urgent", to: rec)

        let (first, second) = try await repo.split(rec, atSeconds: 1.0)
        defer {
            tempFiles += tempFilesForSplitHalf(first)
            tempFiles += tempFilesForSplitHalf(second)
        }
        XCTAssertEqual(first.folder?.id, folder.id)
        XCTAssertEqual(second.folder?.id, folder.id)
        XCTAssertTrue(first.tags.contains { $0.name == "urgent" })
        XCTAssertTrue(second.tags.contains { $0.name == "urgent" })
    }

    // MARK: - Backup shadow (file-based, independent of the SwiftData store)

    /// appendSegments/replaceSegmentsInRange run on @MainActor once per
    /// transcription CHUNK — they must NOT also pay a synchronous
    /// JSON-encode-and-disk-write per chunk. Confirms recording.json only
    /// picks up new segments at snapshotVersion (a run's completion
    /// checkpoint), not on every live append.
    func testLiveAppendDoesNotBackupPerChunk() throws {
        let rec = try makeRecording(title: "Streaming", seconds: 1,
            segs: [(0, 1, "chunk one", nil, nil)])
        XCTAssertNil(BackupService.allRecordingBackups().first { $0.id == rec.id }?.segments.first,
                     "save() backs up the recording as created (no segments yet); appendSegments must not add to it")

        try repo.appendSegments([Segment(startSeconds: 1, endSeconds: 2, text: "chunk two",
                                         speaker: nil, speakerName: nil)], to: rec)
        XCTAssertTrue(BackupService.allRecordingBackups().first { $0.id == rec.id }?.segments.isEmpty ?? true,
                      "a live per-chunk append must not trigger a backup write")

        try repo.snapshotVersion(of: rec, engineId: "e1", engineLabel: "E1")
        let dto = BackupService.allRecordingBackups().first { $0.id == rec.id }
        XCTAssertEqual(dto?.segments.count, 2, "the run-completion checkpoint must capture everything appended")
    }

    func testBackupShadowsRecordingVersionAndOutput() throws {
        let rec = try makeRecording(title: "Backed Up", seconds: 1,
            segs: [(0, 1, "hello", "ME", "Yuri")])
        try repo.snapshotVersion(of: rec, engineId: "e1", engineLabel: "E1")
        try repo.replaceOutput(
            OutputDoc(presetId: "summary", title: "Summary", markdown: "- point one"),
            for: rec)

        let backups = BackupService.allRecordingBackups()
        guard let dto = backups.first(where: { $0.id == rec.id }) else {
            return XCTFail("recording backup not found")
        }
        XCTAssertEqual(dto.title, "Backed Up")
        XCTAssertEqual(dto.segments.count, 1)
        XCTAssertEqual(dto.segments.first?.text, "hello")

        let versions = BackupService.versionBackups(for: rec.id)
        XCTAssertEqual(versions.count, 1)
        XCTAssertEqual(versions.first?.engineId, "e1")

        let outputs = BackupService.outputBackups(for: rec.id)
        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual(outputs.first?.presetId, "summary")
    }

    func testBackupSurvivesRecordingDelete() throws {
        let rec = try makeRecording(title: "Deleted But Backed Up", seconds: 1,
            segs: [(0, 1, "keep me", nil, nil)])
        // recording.json is refreshed at run-completion checkpoints
        // (snapshotVersion/replaceSegments/etc.), not on every live-append —
        // mirrors the real flow where a completed transcription run always
        // snapshots before the recording becomes something a user could see
        // or delete.
        try repo.snapshotVersion(of: rec, engineId: "e1", engineLabel: "E1")
        let id = rec.id
        try repo.delete(rec)

        let dto = BackupService.allRecordingBackups().first { $0.id == id }
        XCTAssertNotNil(dto, "backup must survive a Recording delete — that's the whole point")
        XCTAssertEqual(dto?.segments.first?.text, "keep me")
    }

    // MARK: - Delete safety

    func testClearSegmentsRemovesRows() throws {
        let rec = try makeRecording(title: "t", seconds: 1,
            segs: [(0, 1, "x", nil, nil), (1, 2, "y", nil, nil)])
        try repo.clearSegments(of: rec)
        XCTAssertTrue(rec.segments.isEmpty)
    }

    // MARK: - Audio repoint

    /// Post-record compression repoints the row seconds after Stop — the
    /// user may have deleted the recording by then.
    func testUpdateAudioPathOnDeletedRecordingIsANoOp() throws {
        let rec = try makeRecording(title: "Gone", seconds: 1, segs: [])
        let (id, before) = (rec.id, rec.audioPath)
        try repo.delete(rec)
        XCTAssertNoThrow(try repo.updateAudioPath(URL(fileURLWithPath: "/tmp/gone.m4a"), for: rec))
        BackupService.flush()
        XCTAssertEqual(BackupService.allRecordingBackups().first { $0.id == id }?.audioPath, before,
                       "a deleted recording's backup must not be rewritten")
    }

    /// Crash between the compressor deleting <base>.wav and the row being
    /// repointed: the launch heal finds the .m4a twin.
    func testHealMissingAudioPathRepointsToCompressedTwin() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("heal_\(UUID().uuidString.prefix(6))")
        let m4a = base.appendingPathExtension("m4a")
        FileManager.default.createFile(atPath: m4a.path, contents: Data([0]))
        tempFiles.append(m4a)
        let rec = Recording(title: "Stranded", audioPath: base.appendingPathExtension("wav").path)
        try repo.save(rec)
        let intact = try makeRecording(title: "Intact", seconds: 1, segs: [])
        let intactPath = intact.audioPath

        XCTAssertEqual(repo.healMissingAudioPaths(), 1)
        XCTAssertEqual(rec.audioPath, m4a.path)
        XCTAssertEqual(intact.audioPath, intactPath, "a row whose file exists is left alone")
    }

    func testHealedAudioURLRules() {
        let present: Set<String> = ["/r/a.m4a", "/r/b.wav", "/r/c.wav", "/r/c.m4a"]
        let exists = { present.contains($0) }
        XCTAssertEqual(RecordingRepository.healedAudioURL(for: "/r/a.wav", fileExists: exists)?.path, "/r/a.m4a")
        XCTAssertEqual(RecordingRepository.healedAudioURL(for: "/r/b.m4a", fileExists: exists)?.path, "/r/b.wav")
        XCTAssertNil(RecordingRepository.healedAudioURL(for: "/r/c.wav", fileExists: exists), "file still there")
        XCTAssertNil(RecordingRepository.healedAudioURL(for: "/r/d.wav", fileExists: exists), "no twin either")
    }

    // MARK: - Second-pass refinement splice

    /// Split-track meeting: mic ("ME") and sys rows share one timeline. A
    /// refined chunk replaces only its OWN track's rows in the window.
    func testRefinementSpliceIsSameTrackOnly() throws {
        let rec = try makeRecording(title: "Meeting", seconds: 1, segs: [
            (10, 14, "mic first pass", "ME", "Me"),
            (11, 15, "sys first pass", "SPEAKER_00", nil),
            (31, 33, "mic later", "ME", "Me"),
        ])
        try repo.replaceSegmentsInRange(10, 30, with: [
            Segment(startSeconds: 10, endSeconds: 14, text: "mic refined", speaker: "ME", speakerName: "Me"),
        ], for: rec)
        XCTAssertEqual(Set(rec.segments.map(\.text)), ["mic refined", "sys first pass", "mic later"])

        try repo.replaceSegmentsInRange(10, 30, with: [
            Segment(startSeconds: 11, endSeconds: 15, text: "sys refined", speaker: "SPEAKER_00"),
        ], for: rec)
        XCTAssertEqual(Set(rec.segments.map(\.text)), ["mic refined", "sys refined", "mic later"])
    }

    /// Single-track runs (no "ME" anywhere) keep the plain time splice.
    func testRefinementSpliceSingleTrackReplacesTheWindow() {
        let replaces = RecordingRepository.refinementReplaces(10, 30, replacementSpeakers: [nil])
        XCTAssertTrue(replaces(10, 30, nil))
        XCTAssertTrue(replaces(12, 20, "SPEAKER_01"))
        XCTAssertFalse(replaces(9, 20, nil), "only rows fully inside the window")
        XCTAssertFalse(replaces(25, 31, nil))
    }

    /// An empty replacement names no track — it must not guess and delete
    /// the other side's rows.
    func testRefinementSpliceWithEmptyReplacementReplacesNothing() {
        let replaces = RecordingRepository.refinementReplaces(10, 30, replacementSpeakers: [])
        XCTAssertFalse(replaces(12, 20, "ME"))
        XCTAssertFalse(replaces(12, 20, nil))
    }

    // MARK: - Pending queue

    func testPendingTaskRoundTripAndReplace() throws {
        let rec = Recording(title: "Queued", audioPath: "/tmp/queued.wav")
        try repo.save(rec)
        var params = TranscriptionRunner.Params(file: URL(fileURLWithPath: rec.audioPath),
                                                backend: .whisper, languages: ["Dutch", "English"],
                                                diarize: true, expectedSpeakers: 3)
        repo.savePendingTask(for: rec, params: params)
        params.backend = .parakeet
        repo.savePendingTask(for: rec, params: params)   // re-queue replaces, never duplicates

        let tasks = repo.pendingTasks()
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks.first?.backend, BackendFactory.Kind.parakeet.rawValue)
        XCTAssertEqual(tasks.first?.languages, "Dutch,English")
        XCTAssertEqual(tasks.first?.expectedSpeakers, 3)
        XCTAssertNil(tasks.first?.keepVisibleUntilDone, "an ordinary run reads like a pre-column row")

        repo.removePendingTask(rec.id)
        XCTAssertTrue(repo.pendingTasks().isEmpty)
    }

    /// The Super refinement after a meeting's draft must come back as a
    /// BACKGROUND run after a quit — resumed as a foreground one, its first
    /// chunk wiped the readable draft.
    func testPendingTaskKeepsBackgroundRefinementFlag() throws {
        let rec = Recording(title: "Meeting", audioPath: "/tmp/meeting.wav")
        try repo.save(rec)
        repo.savePendingTask(for: rec, params: .init(file: URL(fileURLWithPath: rec.audioPath),
                                                     backend: .ensemble, diarize: true,
                                                     keepVisibleUntilDone: true))
        XCTAssertEqual(repo.pendingTasks().first?.keepVisibleUntilDone, true)
    }

    func testDeletingRecordingDropsItsPendingTask() throws {
        let rec = Recording(title: "Doomed", audioPath: "/tmp/doomed.wav")
        try repo.save(rec)
        repo.savePendingTask(for: rec, params: .init(file: URL(fileURLWithPath: rec.audioPath)))
        try repo.delete(rec)
        XCTAssertTrue(repo.pendingTasks().isEmpty)
    }
}

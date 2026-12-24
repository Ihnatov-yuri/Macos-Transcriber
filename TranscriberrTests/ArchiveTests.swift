import XCTest
import SwiftData
@testable import Transcriberr

/// The Archive: a flag that hides a recording from "All", the folder lists,
/// Ask and the CLI/MCP, and keeps its folder and tags for the way back.
@MainActor
final class ArchiveTests: XCTestCase {
    var container: ModelContainer!
    var repo: RecordingRepository!
    var backupRoot: URL!

    override func setUp() async throws {
        container = try ModelContainer(
            for: Schema(TranscriberrSchema.models),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        repo = RecordingRepository(context: container.mainContext)
        // Keep BackupService off the real backups folder (see FolderTagTests).
        backupRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcriberr-test-backups-\(UUID().uuidString.prefix(6))")
        setenv("TRANSCRIBERR_BACKUP_ROOT", backupRoot.path, 1)
    }

    override func tearDown() async throws {
        unsetenv("TRANSCRIBERR_BACKUP_ROOT")
        try? FileManager.default.removeItem(at: backupRoot)
    }

    private func make(_ title: String, said text: String = "hello", in folder: Folder? = nil) throws -> Recording {
        let rec = Recording(title: title, audioPath: "/tmp/\(title).wav")
        rec.folder = folder
        try repo.save(rec)
        try repo.appendSegments([Segment(startSeconds: 0, endSeconds: 1, text: text)], to: rec)
        return rec
    }

    func testArchiveKeepsFolderAndTagsAndRestoreBringsThemBack() throws {
        let folder = try repo.createFolder(named: "Blits")
        let rec = try make("Standup", in: folder)
        try repo.setTags(["weekly"], on: rec)

        XCTAssertEqual(try repo.archive([rec]), 1)
        XCTAssertTrue(rec.isArchived)
        XCTAssertEqual(rec.folder?.id, folder.id)
        XCTAssertEqual(rec.tags.map(\.name), ["weekly"])

        XCTAssertEqual(try repo.restore([rec]), 1)
        XCTAssertFalse(rec.isArchived)
        XCTAssertEqual(rec.folder?.id, folder.id)
    }

    func testArchivingTwiceOrRestoringALibraryRecordingChangesNothing() throws {
        let rec = try make("a")
        XCTAssertEqual(try repo.restore([rec]), 0)
        XCTAssertEqual(try repo.archive([rec]), 1)
        let stamp = rec.archivedAtMillis
        XCTAssertEqual(try repo.archive([rec]), 0, "already archived")
        XCTAssertEqual(rec.archivedAtMillis, stamp, "the first date is kept")
    }

    func testDictationHistoryIsNeverArchived() throws {
        let dictation = try repo.createFolder(named: Folder.dictationName, allowReserved: true)
        let spoken = try make("passage", in: dictation)
        XCTAssertEqual(try repo.archive([spoken]), 0)
        XCTAssertFalse(spoken.isArchived)
    }

    func testArchivingAFolderMovesEveryRecordingButKeepsTheFolder() throws {
        let folder = try repo.createFolder(named: "Blits")
        let a = try make("a", in: folder), b = try make("b", in: folder)
        let other = try make("c")
        XCTAssertEqual(try repo.archive(folder: folder), 2)
        XCTAssertTrue(a.isArchived && b.isArchived)
        XCTAssertFalse(other.isArchived)
        XCTAssertEqual(try repo.folders().map(\.name), ["Blits"], "the folder stays")
    }

    func testBackupCarriesTheArchiveAndOldBackupsStillDecode() throws {
        let rec = try make("a")
        try repo.archive([rec])
        let stamp = try XCTUnwrap(rec.archivedAtMillis)
        BackupService.flush()
        let dto = try XCTUnwrap(BackupService.allRecordingBackups().first { $0.id == rec.id })
        XCTAssertEqual(dto.archivedAtMillis, stamp)

        // A backup written before the Archive existed has no such key.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(dto)) as? [String: Any])
        json.removeValue(forKey: "archivedAtMillis")
        let old = try JSONDecoder().decode(BackupService.RecordingDTO.self,
                                           from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.archivedAtMillis)
    }

    func testBackupCarriesTheStartAndTheAppsOwnTitle() throws {
        let rec = try make("a")
        rec.startedAtMillis = 5
        rec.appTitle = "a"
        BackupService.backupRecording(rec)
        BackupService.flush()
        let dto = try XCTUnwrap(BackupService.allRecordingBackups().first { $0.id == rec.id })
        XCTAssertEqual(dto.startedAtMillis, 5)
        XCTAssertEqual(dto.appTitle, "a")
    }

    func testRowsAreOrderedByTheStartTheyShow() throws {
        let long = try make("long"), short = try make("short")
        long.startedAtMillis = 1_000; long.createdAtMillis = 9_000
        short.startedAtMillis = 5_000; short.createdAtMillis = 6_000
        XCTAssertEqual(LibraryFilter.rows([long, short], folderID: nil, showArchive: false, tagID: nil).map(\.title),
                       ["short", "long"])
    }

    // MARK: - What the archive hides

    func testAskReadsTheArchiveOnlyWhenAsked() throws {
        _ = try make("kept", said: "pricing in the Library")
        let hidden = try make("old", said: "pricing at the old job")
        try repo.archive([hidden])

        let context = ModelContext(container)
        XCTAssertEqual(try MeetingAsk.lines(context: context).map(\.title), ["kept"])
        XCTAssertEqual(Set(try MeetingAsk.lines(context: context, includeArchived: true).map(\.title)),
                       ["kept", "old"])
    }

    // MARK: - What each Library view lists

    func testAllFolderAndArchiveViewsAgreeOnWhatIsArchived() throws {
        let blits = try repo.createFolder(named: "Blits")
        let dictation = try repo.createFolder(named: Folder.dictationName, allowReserved: true)
        let kept = try make("kept", in: blits)
        let gone = try make("gone", in: blits)
        let loose = try make("loose")
        let said = try make("said", in: dictation)
        try repo.setTags(["x"], on: gone)
        try repo.archive([gone])
        let all = try repo.all()
        let tag = try XCTUnwrap(try repo.tags().first)

        XCTAssertEqual(Set(LibraryFilter.rows(all, folderID: nil, showArchive: false, tagID: nil).map(\.id)), [kept.id, loose.id],
                       "All leaves out the Archive and dictation history")
        XCTAssertEqual(LibraryFilter.rows(all, folderID: blits.id, showArchive: false, tagID: nil).map(\.id), [kept.id],
                       "a folder's list leaves out what is archived from it")
        XCTAssertEqual(LibraryFilter.rows(all, folderID: nil, showArchive: true, tagID: nil).map(\.id), [gone.id])
        XCTAssertEqual(LibraryFilter.rows(all, folderID: blits.id, showArchive: true, tagID: nil).map(\.id), [gone.id],
                       "the Archive shows everything archived, whatever folder is picked")
        XCTAssertTrue(LibraryFilter.rows(all, folderID: nil, showArchive: false, tagID: tag.id).isEmpty, "a tag finds nothing in All when its only recording is archived")
        XCTAssertEqual(LibraryFilter.rows(all, folderID: dictation.id, showArchive: false, tagID: nil).map(\.id), [said.id])
    }

    // MARK: - Archive Recordings Before…

    func testArchiveBeforeLeavesChosenFoldersAndUntickedRecordingsAlone() throws {
        let interviews = try repo.createFolder(named: "Interviews")
        let blits = try repo.createFolder(named: "Blits")
        func rec(_ title: String, daysAgo: Int, in folder: Folder?) throws -> Recording {
            let r = try make(title, in: folder)
            r.createdAtMillis = Int64(Date().addingTimeInterval(-Double(daysAgo) * 86_400).timeIntervalSince1970 * 1000)
            return r
        }
        let interview = try rec("interview", daysAgo: 30, in: interviews)
        let standup = try rec("standup", daysAgo: 30, in: blits)
        let unfiledOld = try rec("unfiled old", daysAgo: 30, in: nil)
        let unfiledSkipped = try rec("unfiled skipped", daysAgo: 30, in: nil)
        let recent = try rec("recent", daysAgo: 1, in: blits)
        let candidates = LibraryFilter.candidates(try repo.all())
        let cutoff = Date().addingTimeInterval(-7 * 86_400)

        let all = LibraryFilter.chosen(candidates, before: cutoff, keepFolders: [], includeUnfiled: true, skipped: [])
        XCTAssertEqual(Set(all.map(\.id)), [interview.id, standup.id, unfiledOld.id, unfiledSkipped.id], "the old ones, in every folder")

        let picked = LibraryFilter.chosen(candidates, before: cutoff, keepFolders: [interviews.id],
                                          includeUnfiled: true, skipped: [unfiledSkipped.id])
        XCTAssertEqual(Set(picked.map(\.id)), [standup.id, unfiledOld.id])
        XCTAssertFalse(picked.map(\.id).contains(recent.id), "a recording after the day never moves")

        let noUnfiled = LibraryFilter.chosen(candidates, before: cutoff, keepFolders: [interviews.id],
                                             includeUnfiled: false, skipped: [])
        XCTAssertEqual(noUnfiled.map(\.id), [standup.id])

        // Archiving what was chosen leaves the kept folder whole.
        try repo.archive(try repo.all().filter { Set(picked.map(\.id)).contains($0.id) })
        XCTAssertFalse(interview.isArchived)
        XCTAssertTrue(standup.isArchived)
    }

    func testRememberedFoldersSurviveAFolderTheSheetDidNotShow() {
        // Interviews was kept before, is empty today; Coaching is shown and now archived (unticked).
        let next = ArchiveBeforeSheet.remembered(previous: ["Interviews", "Coaching"],
                                                 shown: ["Blits", "Coaching"], kept: [])
        XCTAssertEqual(next, ["Interviews"])
        XCTAssertEqual(ArchiveBeforeSheet.remembered(previous: [], shown: ["Blits"], kept: ["Blits"]), ["Blits"])
    }
}

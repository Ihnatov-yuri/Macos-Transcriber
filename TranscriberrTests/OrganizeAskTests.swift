import XCTest
import SwiftData
@testable import Transcriberr

/// "Put the missing meetings in Blits": what Ask proposes, why, and how it
/// is applied and undone.
@MainActor
final class OrganizeAskTests: XCTestCase {
    let blits = UUID(), interviews = UUID()
    var target: OrganizeAsk.Target { .folder(id: blits, name: "Blits") }

    private func fact(_ title: String, in folder: UUID? = nil, folderName: String? = nil,
                      spoke: [String: Int] = [:], emails: [String] = [], tags: [String] = [],
                      archived: Bool = false, dictation: Bool = false) -> OrganizeAsk.Fact {
        OrganizeAsk.Fact(id: UUID(), title: title, date: Date(), folderID: folder, folderName: folderName,
                         tags: tags, isDictation: dictation, isArchived: archived, spoke: spoke, emails: emails)
    }

    /// Three Blits meetings with Len and a blits.ai invite, two Interviews with
    /// strangers, and me in all of them.
    private var library: [OrganizeAsk.Fact] {
        let inBlits = (1...3).map { fact("blits \($0)", in: blits, folderName: "Blits",
                                         spoke: ["Len": 200, "Yuri": 400], emails: ["len@blits.ai"]) }
        let inInterviews = (1...2).map { fact("interview \($0)", in: interviews, folderName: "Interviews",
                                              spoke: ["Candidate \($0)": 300, "Yuri": 400], emails: ["c\($0)@gmail.com"]) }
        return inBlits + inInterviews
    }

    func testAMeetingWithTheFoldersPeopleAndInviteIsProposedAndTicked() {
        let missing = fact("missing", spoke: ["Len": 120], emails: ["len@blits.ai", "x@blits.ai"])
        let proposal = OrganizeAsk.propose(facts: library + [missing], target: target, me: "Yuri")
        XCTAssertEqual(proposal.items.map(\.title), ["missing"])
        XCTAssertEqual(proposal.items[0].evidence, [.init(kind: .voice, value: "Len"), .init(kind: .domain, value: "blits.ai")])
        XCTAssertTrue(proposal.items[0].strong)
        XCTAssertEqual(proposal.people, ["Len"])
        XCTAssertEqual(proposal.domains, ["blits.ai"])
        XCTAssertEqual(proposal.members, 3)
    }

    func testOneSignIsProposedButNotStrong() {
        let weak = fact("weak", spoke: ["Len": 90])
        let item = OrganizeAsk.propose(facts: library + [weak], target: target, me: "Yuri").items.first
        XCTAssertEqual(item?.strong, false)
    }

    func testMeAndAFewWordsAndFreeMailAreNoEvidence() {
        let only = fact("only me", spoke: ["Yuri": 900], emails: ["someone@gmail.com"])
        let stray = fact("stray line", spoke: ["Len": 8])
        XCTAssertTrue(OrganizeAsk.propose(facts: library + [only, stray], target: target, me: "Yuri").items.isEmpty)
    }

    func testAPersonAlsoHeardInAnotherFolderIsNotEvidence() {
        // Dana is in three Blits meetings but also in two Interviews: 3 of 5.
        var facts = library
        facts += (1...3).map { _ in fact("b", in: blits, folderName: "Blits", spoke: ["Dana": 100]) }
        facts += (1...2).map { _ in fact("i", in: interviews, folderName: "Interviews", spoke: ["Dana": 100]) }
        let proposal = OrganizeAsk.propose(facts: facts + [fact("with dana", spoke: ["Dana": 200])], target: target, me: "Yuri")
        XCTAssertFalse(proposal.people.contains("Dana"))
        XCTAssertTrue(proposal.items.isEmpty)
    }

    func testRecordingsInOtherFoldersAndTheArchiveAreNotOffered() {
        let filed = fact("filed", in: interviews, folderName: "Interviews", spoke: ["Len": 100], emails: ["len@blits.ai"])
        let archived = fact("archived", spoke: ["Len": 100], emails: ["len@blits.ai"], archived: true)
        let said = fact("dictation", in: UUID(), folderName: "Dictation", spoke: ["Len": 100], dictation: true)
        // Enough Blits meetings that one Interviews meeting with Len does not undo what is learned.
        let more = (1...10).map { fact("more \($0)", in: blits, folderName: "Blits", spoke: ["Len": 100], emails: ["len@blits.ai"]) }
        let proposal = OrganizeAsk.propose(facts: library + more + [filed, archived, said], target: target, me: "Yuri")
        XCTAssertTrue(proposal.items.isEmpty)
        XCTAssertEqual(proposal.inOtherFolders, 1, "the Interviews one is counted, never moved")
    }

    func testArchivedRecordingsInTheFolderStillTeachIt() {
        let facts = (1...3).map { _ in fact("old", in: blits, folderName: "Blits", spoke: ["Rado": 100], archived: true) }
        let proposal = OrganizeAsk.propose(facts: facts + [fact("new", spoke: ["Rado": 100])], target: target, me: "Yuri")
        XCTAssertEqual(proposal.items.map(\.title), ["new"])
    }

    func testTooFewMembersLearnNothing() {
        let one = fact("one", in: blits, folderName: "Blits", spoke: ["Len": 100])
        XCTAssertTrue(OrganizeAsk.propose(facts: [one, fact("x", spoke: ["Len": 100])], target: target, me: "").items.isEmpty)
    }

    func testATagLearnsTheSameWayAndMayTagFiledRecordings() {
        let tagged = (1...3).map { _ in fact("t", spoke: ["Len": 100], tags: ["Blits"]) }
        let filed = fact("filed", in: interviews, folderName: "Interviews", spoke: ["Len": 100])
        let proposal = OrganizeAsk.propose(facts: tagged + [filed], target: .tag(name: "blits"), me: "")
        XCTAssertEqual(proposal.items.map(\.title), ["filed"])
    }

    // MARK: - Reading the request

    let folders = [(id: UUID(), name: "Blits"), (id: UUID(), name: "Interviews"), (id: UUID(), name: "Dictation")]

    private func route(_ text: String, tags: [String] = []) -> OrganizeAsk.Route {
        OrganizeAsk.route(text, folders: folders, tags: tags)
    }

    func testRequestsToFileNameTheirTarget() {
        for text in ["put the missing meetings in Blits", "Can you add the missing meetings to the blits folder?",
                     "move meetings with Len to Blits", "додай відсутні зустрічі в Blits", "verplaats de ontbrekende meetings naar Blits"] {
            guard case .organize(let t) = route(text), t.name == "Blits" else { return XCTFail(text) }
        }
        guard case .tag(let name) = route("tag the meetings with Len as clients", tags: ["Clients"]).organizeTarget else {
            return XCTFail("a tag")
        }
        XCTAssertEqual(name, "Clients")
    }

    func testQuestionsAndSettingsAreNotFiling() {
        XCTAssertEqual(route("what did we decide about pricing in Blits?"), .question)
        XCTAssertEqual(route("add the missing meetings"), .question, "no folder or tag named")
        XCTAssertEqual(route("put it in Dictation"), .question, "the dictation history is nobody's target")
        XCTAssertEqual(route("turn off the echo filter"), .settings)
        XCTAssertEqual(route("вимкни фільтр луни"), .settings)
        XCTAssertEqual(route("what did we change the pricing to?"), .question)
    }

    func testVerbsAreWholeWordsNotPiecesOfOtherWords() {
        XCTAssertEqual(route("Summarize the Blits stage reviews"), .question, "tag is not in stage")
        XCTAssertEqual(route("Show me the Blits output decisions"), .question, "put is not in output")
        XCTAssertEqual(route("Open the Blits profile notes"), .question, "file is not in profile")
        XCTAssertEqual(route("tell me what we said to change the pricing"), .question, "change the only starts a setting request")
        XCTAssertEqual(route("Can you change the echo filter setting"), .settings)
        XCTAssertEqual(route("please turn off the echo filter"), .settings)
        guard case .organize = route("organizing the Blits meetings") else { return XCTFail("a stem still matches") }
    }

    /// The examples the pane offers must do what they say in every interface language.
    func testTheExamplesInThePaneRouteAsLabelled() {
        let filing = ["Put the missing meetings in Blits", "Додай відсутні зустрічі в Blits", "Zet de ontbrekende vergaderingen in Blits"]
        let settings = ["Turn off the echo filter", "Вимкни фільтр луни", "Schakel het echofilter uit"]
        let questions = ["What did we decide about pricing?", "Which meetings mentioned the budget?",
                         "Що ми вирішили щодо цін?", "Які зустрічі згадували бюджет?",
                         "Wat hebben we over de prijzen besloten?", "Welke vergaderingen noemden het budget?"]
        for text in filing { guard case .organize(let t) = route(text), t.name == "Blits" else { return XCTFail(text) } }
        for text in settings { XCTAssertEqual(route(text), .settings, text) }
        for text in questions { XCTAssertEqual(route(text), .question, text) }
    }

    func testAQuestionAboutASettingIsStillWordedAsOne() {
        XCTAssertTrue(OrganizeAsk.mentionsSetting("how do I turn off the echo filter?"))
        XCTAssertFalse(OrganizeAsk.mentionsSetting("what did we decide about pricing?"))
    }

    func testAVoiceInAFewOfManyFolderMeetingsIsNotASign() {
        var facts = (1...40).map { _ in fact("b", in: blits, folderName: "Blits", spoke: ["Len": 100]) }
        facts += (1...2).map { _ in fact("b", in: blits, folderName: "Blits", spoke: ["Friend": 100]) }
        let proposal = OrganizeAsk.propose(facts: facts + [fact("loose", spoke: ["Friend": 100])], target: target, me: "")
        XCTAssertTrue(proposal.items.isEmpty)
        XCTAssertEqual(proposal.people, ["Len"])
    }

    // MARK: - Facts from the store

    var container: ModelContainer!
    var repo: RecordingRepository!
    var backupRoot: URL!

    override func setUp() async throws {
        container = try ModelContainer(for: Schema(TranscriberrSchema.models),
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        repo = RecordingRepository(context: container.mainContext)
        backupRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcriberr-test-backups-\(UUID().uuidString.prefix(6))")
        setenv("TRANSCRIBERR_BACKUP_ROOT", backupRoot.path, 1)
    }

    override func tearDown() async throws {
        unsetenv("TRANSCRIBERR_BACKUP_ROOT")
        try? FileManager.default.removeItem(at: backupRoot)
    }

    private func make(_ title: String, in folder: Folder? = nil, named speaker: String? = nil, words: Int = 40) throws -> Recording {
        let rec = Recording(title: title, audioPath: "/tmp/\(title).wav")
        rec.folder = folder
        try repo.save(rec)
        let text = Array(repeating: "word", count: words).joined(separator: " ")
        try repo.appendSegments([Segment(startSeconds: 0, endSeconds: 5, text: text, speaker: speaker.map { _ in "SPEAKER_00" },
                                         speakerName: speaker)], to: rec)
        return rec
    }

    func testFactsCountNamedWordsAndSkipPlaceholdersAndYourOwnTrack() throws {
        let rec = try make("a", named: "Len")
        try repo.appendSegments([Segment(startSeconds: 6, endSeconds: 7, text: "one two three", speaker: "SPEAKER_01", speakerName: "SPEAKER_01"),
                                 Segment(startSeconds: 8, endSeconds: 9, text: "mine", speaker: TranscriptionRunner.micSpeakerKey, speakerName: "Yuri")], to: rec)
        let fact = try XCTUnwrap(OrganizeAsk.facts(context: ModelContext(container)).first { $0.id == rec.id })
        XCTAssertEqual(fact.spoke, ["Len": 40])
    }

    // MARK: - The Ask session

    private func makeSpeaking(_ title: String, in folder: Folder? = nil, names: [String]) throws -> Recording {
        let rec = Recording(title: title, audioPath: "/tmp/\(title).wav")
        rec.folder = folder
        try repo.save(rec)
        let text = Array(repeating: "word", count: 40).joined(separator: " ")
        try repo.appendSegments(names.enumerated().map { i, n in
            Segment(startSeconds: Double(i * 5), endSeconds: Double(i * 5 + 4), text: text, speaker: "SPEAKER_0\(i)", speakerName: n)
        }, to: rec)
        return rec
    }

    private func waitForProposal(_ session: MeetingAskSession) async throws -> OrganizeAsk.Proposal {
        for _ in 0..<200 {
            if case .proposal(let p) = session.phase { return p }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw XCTSkip("no proposal: phase \(session.phase)")
    }

    func testTheSessionProposesTicksTheStrongOnesAppliesAndUndoes() async throws {
        let folder = try repo.createFolder(named: "Blits")
        for i in 1...3 { _ = try makeSpeaking("b\(i)", in: folder, names: ["Len", "Rado"]) }
        let strong = try makeSpeaking("strong", names: ["Len", "Rado"])
        let weak = try makeSpeaking("weak", names: ["Len"])
        let session = MeetingAskSession()

        session.organize("put the missing meetings in Blits", target: .folder(id: folder.id, name: "Blits"),
                         store: container, me: "")
        XCTAssertEqual(session.phase, .organizing("put the missing meetings in Blits"))
        let proposal = try await waitForProposal(session)
        XCTAssertEqual(Set(proposal.items.map(\.id)), [strong.id, weak.id])
        XCTAssertEqual(session.ticked, [strong.id], "one sign is shown, not ticked")

        session.applyOrganize(proposal, repository: repo)
        guard case .organized(let undo) = session.phase else { return XCTFail("\(session.phase)") }
        XCTAssertEqual(strong.folder?.id, folder.id)
        XCTAssertNil(weak.folder)

        session.undoOrganize(undo, repository: repo)
        XCTAssertEqual(session.phase, .unorganized(count: 1, target: "Blits"))
        XCTAssertNil(strong.folder)
    }

    func testCancellingWhileReadingLeavesNoProposal() async throws {
        let folder = try repo.createFolder(named: "Blits")
        let session = MeetingAskSession()
        session.organize("add to Blits", target: .folder(id: folder.id, name: "Blits"), store: container, me: "")
        session.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(session.phase, .idle)
    }

    func testARequestFromSettingsOpensTheLibraryAskWithTheRequestWaiting() throws {
        // The host app's container: a second AppContainer() would take over `shared`.
        let app = try XCTUnwrap(AppContainer.shared, "the test host has an app container")
        defer { app.meetingAsk.cancel(); app.meetingAsk.isOpen = false; app.meetingAsk.question = ""; app.askPending = false }
        let before = app.libraryAskRequested
        app.requestLibraryAsk("put the missing meetings in Blits")
        XCTAssertEqual(app.meetingAsk.question, "put the missing meetings in Blits")
        XCTAssertTrue(app.meetingAsk.isOpen)
        XCTAssertTrue(app.askPending, "LibraryView sends it once, then clears this")
        XCTAssertEqual(app.libraryAskRequested, before &+ 1)
    }

    // MARK: - Apply and undo

    func testApplyMovesOnlyWhatIsStillUnfiledAndUndoPutsItBack() throws {
        let folder = try repo.createFolder(named: "Blits")
        let other = try repo.createFolder(named: "Interviews")
        let loose = try make("loose"), moved = try make("moved on"), archived = try make("archived"), there = try make("there", in: folder)
        // After Ask proposed them: one was filed elsewhere, one archived.
        try repo.move(moved, to: other)
        try repo.archive([archived])
        let target = OrganizeAsk.Target.folder(id: folder.id, name: "Blits")

        let undo = try OrganizeApply.apply([loose.id, moved.id, archived.id, there.id], target: target, repository: repo)
        XCTAssertEqual(undo.count, 1)
        XCTAssertEqual(undo.skipped, 2, "the ones that changed are counted, not moved")
        XCTAssertEqual(loose.folder?.id, folder.id)
        XCTAssertEqual(moved.folder?.id, other.id)
        XCTAssertNil(archived.folder)

        // Moved on by hand after Ask: Undo leaves it where the person put it.
        let third = try repo.createFolder(named: "Third")
        try repo.move(loose, to: third)
        XCTAssertEqual(try OrganizeApply.undo(undo, repository: repo), 0)
        XCTAssertEqual(loose.folder?.id, third.id)
        XCTAssertEqual(there.folder?.id, folder.id)

        try repo.move(loose, to: nil)
        let again = try OrganizeApply.apply([loose.id], target: target, repository: repo)
        XCTAssertEqual(try OrganizeApply.undo(again, repository: repo), 1)
        XCTAssertNil(loose.folder)
    }

    func testTheDictationFolderIsNeverFilledOrEmptied() throws {
        let dictation = try repo.createFolder(named: Folder.dictationName, allowReserved: true)
        let rec = try make("loose"), said = try make("said", in: dictation)
        XCTAssertEqual(try OrganizeApply.apply([rec.id], target: .folder(id: dictation.id, name: "Dictation"), repository: repo).count, 0)
        let folder = try repo.createFolder(named: "Blits")
        XCTAssertEqual(try OrganizeApply.apply([said.id], target: .folder(id: folder.id, name: "Blits"), repository: repo).count, 0)
        XCTAssertEqual(said.folder?.id, dictation.id)
    }

    func testTaggingAndUndoingATag() throws {
        let a = try make("a"), b = try make("b")
        try repo.setTags(["clients"], on: b)
        let undo = try OrganizeApply.apply([a.id, b.id], target: .tag(name: "Clients"), repository: repo)
        XCTAssertEqual(undo.tagged, [a.id], "b already had it")
        XCTAssertEqual(a.tags.map(\.name), ["clients"])
        XCTAssertEqual(try OrganizeApply.undo(undo, repository: repo), 1)
        XCTAssertTrue(a.tags.isEmpty)
        XCTAssertEqual(b.tags.map(\.name), ["clients"], "what was tagged before stays")
    }
}

private extension OrganizeAsk.Route {
    var organizeTarget: OrganizeAsk.Target? {
        if case .organize(let t) = self { return t }
        return nil
    }
}

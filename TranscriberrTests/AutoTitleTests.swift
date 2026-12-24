import XCTest
@testable import Transcriberr

final class AutoTitleTests: XCTestCase {

    func testShortTranscriptIsReadWhole() {
        let s = AutoTitle.sample([(5, "the kiosk rollout"), (0, "Hello everyone, today we look at"), (9, "for CBQ branches")])
        XCTAssertEqual(s, "Hello everyone, today we look at the kiosk rollout for CBQ branches")
    }

    func testTooLittleTextGivesNothing() {
        XCTAssertNil(AutoTitle.sample([(0, "Hi."), (2, "Hello?")]))
    }

    func testLongTranscriptIsSampledAcrossTheTimeline() {
        // An hour of lines: greetings at the start, the subject later on.
        var segs: [(start: Double, text: String)] = [(0, "Happy Friday everyone, how was the weekend?")]
        for i in 1..<600 {
            let topic = i < 300 ? "budget planning for the node migration" : "the Bank Audi demo deck review"
            segs.append((Double(i) * 6, "Line \(i) about \(topic) and what comes next."))
        }
        let s = AutoTitle.sample(segs)!
        XCTAssertLessThanOrEqual(MeetingBriefBuilder.estimatedTokens(s), AutoTitle.tokenBudget + 20)
        XCTAssertFalse(s.contains("Happy Friday"), "the opening small talk is skipped")
        XCTAssertTrue(s.contains("node migration"))
        XCTAssertTrue(s.contains("Bank Audi"), "the second half of the recording is read too")
        XCTAssertTrue(s.contains("Line 5"), "slices are consecutive lines")
    }

    func testCleanStripsModelNoise() {
        XCTAssertEqual(AutoTitle.clean("**Title:** \"Kiosk Rollout For CBQ.\"\n\nHope this helps"), "Kiosk Rollout For CBQ")
        XCTAssertEqual(AutoTitle.clean("  Node Migration Plan  "), "Node Migration Plan")
        XCTAssertNil(AutoTitle.clean("\n  \n"))
        XCTAssertNil(AutoTitle.clean("Ok"))
        XCTAssertNil(AutoTitle.clean(String(repeating: "Word ", count: 30)))
    }
}

final class AutoTitleDefaultTitleTests: XCTestCase {
    private typealias Jobs = TranscriptionJobManager

    func testDefaultTitlesAreNamed() {
        for title in ["Meeting 26/10/2026, 13:08", "Recording 2026-10-26 12:24", "Meeting 10/26/26, 1:08 PM",
                      "Meeting 26.10.26, 13:08", "Meeting 26. 10. 2026 13:08", "Meeting 10/26/26, 1:08\u{202F}PM", "Recording_1792141249733",
                      "Recording_2026-10-26_12-24-00-AB12"] {
            XCTAssertTrue(Jobs.isDefaultTitle(title), title)
            XCTAssertTrue(Jobs.shouldAutoTitle(title, appTitle: nil), title)
        }
    }

    /// A re-run, or the background Super run, replaced these: a plain title
    /// was taken for one the app had made.
    func testTypedTitlesAreKept() {
        for title in ["CBQ weekly", "1-1 Len", "Roadmap Q1 2027", "Meeting prep for Kees", "Meeting 2 with Kees",
                      "Meeting 1-1 Len", "Meeting 26/10/2026 budget review with Kees",
                      "Meeting 26/10/2026, 13:08 + CBQ weekly", "Recording_2026 plans", "Recording_1st_interview_Kees", "Meeting_2026-budget-review", "Recordings of the team", "Call with Kees",
                      "Node Migration And Bot Updates: follow-up"] {
            XCTAssertFalse(Jobs.shouldAutoTitle(title, appTitle: nil), title)
            XCTAssertFalse(Jobs.shouldAutoTitle(title, appTitle: "Kiosk Rollout Plan"), title)
        }
    }

    /// Super still improves on the draft's title.
    func testTheAppsOwnTitleMayBeReplaced() {
        XCTAssertTrue(Jobs.shouldAutoTitle("Kiosk Rollout Plan", appTitle: "Kiosk Rollout Plan"))
        // The launch catch-up leaves it alone.
        XCTAssertFalse(Jobs.isDefaultTitle("Kiosk Rollout Plan"))
    }

    /// Regions whose dates the pattern does not know, and split parts.
    func testUnnamedByTheStoredTitle() {
        for title in ["Meeting 2026-10-26 13 h 08", "Meeting 26/10/2026, 13:08 (1)"] {
            XCTAssertTrue(Jobs.isUnnamed(title, appTitle: title), title)
            XCTAssertFalse(Jobs.isUnnamed(title, appTitle: nil), title)
        }
        XCTAssertFalse(Jobs.isUnnamed("Kiosk Rollout Plan", appTitle: "Kiosk Rollout Plan"))
    }

    func testPlainFileNames() {
        XCTAssertTrue(Jobs.isPlainFileName("New Recording 5"))
        XCTAssertFalse(Jobs.isPlainFileName("Kickoff: Kees"))
    }
}

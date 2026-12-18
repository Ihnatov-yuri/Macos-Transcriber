import SwiftData
import XCTest
@testable import Transcriberr

/// The launch-time name harvest read every transcript on the main context
/// and froze the window for most of a second at each launch (field report,
/// [hang] in `refreshLearnedTerms`). It now reads on a context of its own,
/// off the main thread; this pins that the off-main read sees the library.
final class LearnedTermsReadTests: XCTestCase {

    @MainActor
    func testTranscriptsAreReadOffTheMainThreadInSpokenOrder() async throws {
        let container = try ModelContainer(for: Schema(TranscriberrSchema.models),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let repo = RecordingRepository(context: container.mainContext)
        let rec = Recording(title: "Kaiko sync", audioPath: "/tmp/none.wav", durationSeconds: 20,
                            transcribedWithBackend: "parakeet")
        try repo.save(rec)
        try repo.appendSegments([Segment(startSeconds: 10, endSeconds: 20, text: "then Blits"),
                                 Segment(startSeconds: 0, endSeconds: 10, text: "first Kaiko")], to: rec)

        let store = repo.container
        let items = try await Task.detached(priority: .utility) {
            XCTAssertFalse(Thread.isMainThread)
            return try DictationController.transcriptTexts(in: store)
        }.value
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.recording, rec.id)
        XCTAssertEqual(items.first?.text, "first Kaiko\nthen Blits")
    }
}

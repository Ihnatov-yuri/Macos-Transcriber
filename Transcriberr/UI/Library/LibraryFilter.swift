import Foundation

/// Which recordings each Library view lists, and which ones "Archive
/// Recordings Before…" may move (see `Recording.archivedAtMillis`). Plain
/// functions of the recordings, so the rules can be tested without the view.
enum LibraryFilter {
    /// What "All" means: recordings, without dictation history or the Archive.
    static func library(_ all: [Recording]) -> [Recording] {
        all.filter { $0.folder?.isDictation != true && !$0.isArchived }
    }

    /// The Archive view: every archived recording, whatever folder it keeps.
    static func archive(_ all: [Recording]) -> [Recording] {
        all.filter { $0.isArchived && $0.folder?.isDictation != true }
    }

    /// The rows before Find: the Archive, or one folder, or All, then the tag.
    /// A folder's list leaves out what is archived from it.
    static func rows(_ all: [Recording], folderID: UUID?, showArchive: Bool, tagID: UUID?) -> [Recording] {
        var rows: [Recording]
        if showArchive {
            rows = archive(all)
        } else if let folderID {
            rows = all.filter { $0.folder?.id == folderID && !$0.isArchived }
        } else {
            rows = library(all)
        }
        if let tagID {
            rows = rows.filter { rec in rec.tags.contains { $0.id == tagID } }
        }
        // By the time each row shows. The query sorts by when they stopped:
        // a long meeting would sit above a short one that began later.
        return rows.map { ($0, $0.startedAt) }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    // MARK: - Archive Recordings Before…

    struct Candidate: Identifiable, Equatable {
        let id: UUID
        let title: String
        let date: Date
        let folderID: UUID?
        let folderName: String?
    }

    static func candidates(_ all: [Recording]) -> [Candidate] {
        library(all).map {
            Candidate(id: $0.id, title: $0.title,
                      date: Date(timeIntervalSince1970: TimeInterval($0.createdAtMillis) / 1000),
                      folderID: $0.folder?.id, folderName: $0.folder?.shownName)
        }
    }

    /// The recordings the sheet would move: older than `cutoff`, not in a
    /// folder the user keeps, and (when in no folder) not unticked one by one.
    static func chosen(_ candidates: [Candidate], before cutoff: Date, keepFolders: Set<UUID>,
                       includeUnfiled: Bool, skipped: Set<UUID>) -> [Candidate] {
        candidates.filter { c in
            guard c.date < cutoff else { return false }
            guard let folder = c.folderID else { return includeUnfiled && !skipped.contains(c.id) }
            return !keepFolders.contains(folder)
        }
    }
}

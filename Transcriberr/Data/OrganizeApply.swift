import Foundation

/// Files the recordings the person ticked, and puts them back on Undo.
enum OrganizeApply {
    /// What one apply changed, enough to reverse exactly that.
    nonisolated struct Undo: Equatable {
        var target: OrganizeAsk.Target
        /// Recordings moved into a folder, with the folder each came from.
        var moved: [Move] = []
        /// Recordings that were given the tag (those that had it are not here).
        var tagged: [UUID] = []
        /// Ticked recordings left alone because they were filed elsewhere or
        /// archived after the proposal was made.
        var skipped = 0

        nonisolated struct Move: Equatable {
            var id: UUID
            var from: UUID?
        }

        var count: Int { moved.count + tagged.count }
    }

    /// Recordings that changed since the proposal (filed elsewhere, archived)
    /// stay as they are and are counted in `skipped`.
    static func apply(_ ids: [UUID], target: OrganizeAsk.Target, repository: RecordingRepository) throws -> Undo {
        var undo = Undo(target: target)
        switch target {
        case .folder(let folderID, _):
            guard let folder = try repository.folders().first(where: { $0.id == folderID }), !folder.isDictation else { return undo }
            for id in ids {
                guard let rec = try repository.get(id: id), !rec.isDeleted, rec.folder?.id != folderID else { continue }
                // Only what is still unfiled and in the Library, as when it was proposed.
                guard rec.folder == nil, !rec.isArchived else { undo.skipped += 1; continue }
                let from = rec.folder?.id
                try repository.move(rec, to: folder)
                undo.moved.append(.init(id: id, from: from))
            }
        case .tag(let name):
            for id in ids {
                guard let rec = try repository.get(id: id), !rec.isDeleted,
                      !rec.tags.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { continue }
                guard !rec.isArchived else { undo.skipped += 1; continue }
                try repository.addTag(named: name, to: rec)
                undo.tagged.append(id)
            }
        }
        return undo
    }

    /// Puts back what `apply` changed. A recording moved on since (to
    /// another folder) is left where the person put it.
    @discardableResult
    static func undo(_ undo: Undo, repository: RecordingRepository) throws -> Int {
        var restored = 0
        switch undo.target {
        case .folder(let folderID, _):
            let folders = try repository.folders()
            for move in undo.moved {
                guard let rec = try repository.get(id: move.id), !rec.isDeleted, rec.folder?.id == folderID else { continue }
                try repository.move(rec, to: move.from.flatMap { id in folders.first { $0.id == id } })
                restored += 1
            }
        case .tag(let name):
            for id in undo.tagged {
                guard let rec = try repository.get(id: id), !rec.isDeleted,
                      let tag = rec.tags.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { continue }
                try repository.removeTag(tag, from: rec)
                restored += 1
            }
        }
        return restored
    }
}

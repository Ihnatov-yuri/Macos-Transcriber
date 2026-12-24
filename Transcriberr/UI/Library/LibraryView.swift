import SwiftUI
import SwiftData
import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Port of Android `recordings/RecordingsListScreen.kt`.
/// Two-column layout (list on the left, detail on the right) within the
/// section detail pane — no nested split view, so margins line up cleanly.
struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppContainer.self) private var container
    @Query(sort: \Recording.createdAtMillis, order: .reverse) private var all: [Recording]
    @Query(sort: \Folder.sortOrder) private var allFolders: [Folder]
    @Query(sort: \Tag.name) private var allTags: [Tag]

    @State private var query: String = ""
    @FocusState private var findFocused: Bool
    @State private var selection: Recording?
    @State private var deleting: Recording?
    /// Recordings a merge is reading: not deletable until it is done.
    @State private var mergingIDs: Set<UUID> = []
    /// The recording "Merge with…" was opened on (its picker sheet is up).
    @State private var mergeSourceID: UUID?
    @State private var importError: String?
    @State private var selectedFolderID: UUID?
    /// The Archive view (see `Recording.archivedAtMillis`).
    @State private var showArchive = false
    @State private var archivingBefore = false
    @State private var selectedTagID: UUID?
    /// The debounced query, and the recordings whose TRANSCRIPT matches it.
    ///
    /// Walking `rec.segments` for every recording on every body evaluation
    /// in `filtered` would fault the entire segment relationship of the
    /// entire library. Body re-runs on every keystroke AND on every `@Query`
    /// invalidation, which during a transcription run is once per chunk, so
    /// typing in FIND froze per character and got worse while a job streamed.
    /// One `Segment` predicate fetch per settled query avoids all of it.
    @State private var appliedQuery = ""
    @State private var transcriptMatches: Set<UUID> = []

    private let listColumnWidth: CGFloat = 380

    var body: some View {
        HStack(spacing: 0) {
            listColumn
                .frame(width: listColumnWidth)
                .background(AppColor.base)

            Rectangle().fill(AppColor.hair).frame(width: 1)

            Group {
                if ask.isOpen {
                    askPane
                // A recording deleted elsewhere (a join after a crash
                // removes its parts) is never shown.
                } else if let selection, selection.modelContext != nil, !selection.isDeleted {
                    DetailView(recording: selection,
                               onClose: { self.selection = nil },
                               searchQuery: transcriptMatches.contains(selection.id) ? appliedQuery : "",
                               isMerging: mergingIDs.contains(selection.id) || container.joiningIDs.contains(selection.id))
                } else {
                    emptyState
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppColor.base)
        }
        .onAppear {
            if container.askPending {
                // Asked in Settings: the answer takes the pane, not the last recording.
                selection = nil
                sendPendingAsk()
            } else if selection == nil, let id = container.librarySelection {
                selection = try? container.repository.get(id: id)
            }
        }
        .onChange(of: container.libraryAskRequested) {
            selection = nil
            sendPendingAsk()
        }
        .onChange(of: selection?.id) { _, id in
            container.librarySelection = id
            // A row picked on the left takes the pane; Ask brings the answer back.
            if id != nil { ask.isOpen = false }
        }
        // Set from outside while the Library shows: a crash-recovery join
        // moves the open pane to the joined recording.
        .onChange(of: container.librarySelection) { _, id in
            if let id, id != selection?.id, let joined = try? container.repository.get(id: id) { selection = joined }
        }
        // ⌘⌫ from the menu bar: the same confirmation as the row's Delete….
        .onChange(of: container.deleteRecordingRequested) {
            let shown = ask.isOpen ? ask.opened.flatMap { try? container.repository.get(id: $0.id) } : selection
            if let rec = shown, rec.modelContext != nil, !mergingIDs.contains(rec.id), !container.joiningIDs.contains(rec.id) { deleting = rec }
        }
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
            // Clearing applies at once: waiting here would show the stale filtered
            // list for a moment, with every folder count looking wrong.
            guard !q.isEmpty else {
                appliedQuery = ""
                transcriptMatches = []
                return
            }
            // Settle first: no fetch while the user is still typing.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let descriptor = FetchDescriptor<Segment>(
                predicate: #Predicate { $0.text.localizedStandardContains(q) }
            )
            let hits = (try? context.fetch(descriptor)) ?? []
            transcriptMatches = Set(hits.compactMap { $0.recording?.id })
            appliedQuery = q
        }
        .onChange(of: allFolders.map(\.id)) { _, ids in
            if let sel = selectedFolderID, !ids.contains(sel) { selectedFolderID = nil }
        }
        .onChange(of: allTags.map(\.id)) { _, ids in
            if let sel = selectedTagID, !ids.contains(sel) { selectedTagID = nil }
        }
        .sheet(isPresented: $archivingBefore) {
            ArchiveBeforeSheet(candidates: LibraryFilter.candidates(all),
                               onArchive: archive(ids:), onCancel: { archivingBefore = false })
        }
        .alert("Import failed", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
    }

    // MARK: - Ask

    private var ask: MeetingAskSession { container.meetingAsk }

    /// A request typed in Settings that was about the meetings.
    private func sendPendingAsk() {
        guard container.askPending else { return }
        container.askPending = false
        ask.submit(container: container,
                   includeArchived: UserDefaults.standard.bool(forKey: MeetingAskPane.includeArchiveKey))
    }

    @ViewBuilder private var askPane: some View {
        if let opened = ask.opened, let rec = try? container.repository.get(id: opened.id), !rec.isDeleted {
            VStack(spacing: 0) {
                HStack {
                    TapButton { ask.opened = nil } label: {
                        LitButtonChrome(.ghost, compact: true) { Text("\u{2190} Back to the answer") }
                    }
                    Spacer()
                }
                .padding(.horizontal, AppMetric.m).padding(.vertical, AppMetric.s)
                Hairline()
                DetailView(recording: rec, onClose: { ask.opened = nil }, startAt: opened.at,
                           isMerging: mergingIDs.contains(rec.id) || container.joiningIDs.contains(rec.id))
                    .id("\(opened.id)-\(opened.at)")
            }
        } else {
            MeetingAskPane(ask: ask, hasArchive: all.contains(where: \.isArchived),
                           exampleFolder: allFolders.filter { !$0.isDictation }.max { $0.recordings.count < $1.recordings.count }?.name, onSubmit: {
                ask.submit(container: container,
                           includeArchived: UserDefaults.standard.bool(forKey: MeetingAskPane.includeArchiveKey))
            }, onOpen: { source in
                ask.opened = (source.passage.recordingID, source.passage.start)
            }, onClose: {
                ask.isOpen = false
            }, onOpenRecording: { id in
                ask.opened = (id, 0)
            }, onApplyOrganize: { proposal in
                ask.applyOrganize(proposal, repository: container.repository)
            }, onUndoOrganize: { undo in
                ask.undoOrganize(undo, repository: container.repository)
            }, onApplySettings: { changes in
                ask.applySettings(changes, container: container)
            }, onUndoSettings: { snapshot in
                ask.undoSettings(snapshot, container: container)
            })
        }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        Sheet {
            VStack(alignment: .leading, spacing: 12) {
                Spacer()
                Text("No recording selected").uiLabel(11, color: AppColor.ink3)
                Text("Pick a recording on the left, or tap + Import to bring one in.")
                    .font(AppFont.text(20))
                    .foregroundStyle(AppColor.ink2)
                    .frame(maxWidth: 420, alignment: .leading)
                Spacer()
            }
            .padding(AppMetric.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - List column

    private var listColumn: some View {
        Sheet {
            VStack(alignment: .leading, spacing: 0) {
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        BrandStrip {
                            Text(Bundle.versionBadge).uiLabel(9, color: AppColor.ink3)
                        }
                        .padding(.horizontal, AppMetric.sheetPadding)
                        .padding(.top, AppMetric.sheetVerticalPadding)
                        .padding(.bottom, AppMetric.sheetVerticalPadding)

                        InkRule()
                        Spacer().frame(height: AppMetric.l)

                        SectionIndex(1, String(localized: "Library"), summary: countSummary())
                            .padding(.horizontal, AppMetric.sheetPadding)

                        Spacer().frame(height: AppMetric.l)
                        metricStrip
                        Spacer().frame(height: AppMetric.l)
                        InkRule()
                        Spacer().frame(height: AppMetric.s)

                        FolderStrip(folders: allFolders, selectedFolderID: $selectedFolderID,
                                    showArchive: $showArchive,
                                    archivedCount: all.filter { $0.isArchived && $0.folder?.isDictation != true }.count,
                                    onArchiveBefore: { archivingBefore = true })
                            .padding(.horizontal, AppMetric.sheetPadding)
                        if !allTags.isEmpty {
                            Spacer().frame(height: 6)
                            TagFilterMenu(tags: allTags, selectedTagID: $selectedTagID)
                                .padding(.horizontal, AppMetric.sheetPadding)
                        }

                        Spacer().frame(height: AppMetric.sheetVerticalPadding)

                        EyebrowRow(String(localized: "Recordings")) {
                            EmptyView()
                        } right: {
                            TapButton {
                                selection = nil
                                ask.opened = nil
                                ask.isOpen = true
                            } label: {
                                LitButtonChrome(.ghost, compact: true) {
                                    Label("Ask", systemImage: "sparkles").labelStyle(.titleAndIcon)
                                }
                            }
                            .accessibilityLabel("Ask your meetings")
                            TapButton { importFile() } label: {
                                LitButtonChrome(.ghost, compact: true) { Text("+ Import") }
                            }

                            Text("Newest ↓").uiLabel(10, color: AppColor.ink2)
                        }
                        .padding(.horizontal, AppMetric.sheetPadding)

                        Spacer().frame(height: AppMetric.s)
                        searchField.padding(.horizontal, AppMetric.sheetPadding).id("find")
                        Spacer().frame(height: 6)

                        listRows
                    }
                }
                .scrollContentBackground(.hidden)
                .background {
                    // ⌘F: to the field, wherever the list is scrolled.
                    Button("Find in Library") {
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("find", anchor: .top) }
                        findFocused = true
                    }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
                }
                }
            }
        }
    }

    // MARK: - Metric strip

    private var metricStrip: some View {
        let recs = library
        return HStack(spacing: 0) {
            metricCell(value: "\(recs.count)", label: String(localized: "Recs", comment: "Library metric: number of recordings, abbreviated"))
            VRule().frame(height: 60)
            metricCell(value: formatHM(recs.reduce(0) { $0 + $1.durationSeconds }), label: String(localized: "Total", comment: "Library metric: total recorded time"))
            VRule().frame(height: 60)
            let langs = Set(recs.compactMap { $0.sourceLanguage }).count
            metricCell(value: "\(langs)", label: String(localized: "Langs", comment: "Library metric: number of languages, abbreviated"))
        }
        .frame(height: 72)
        .padding(.horizontal, AppMetric.sheetPadding)
    }

    private func metricCell(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            BigNumber(value, size: 30)
            Text(label).uiLabel(9, color: AppColor.ink2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
    }

    // MARK: - Search field

    private var searchField: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Find").uiLabel(9, color: AppColor.ink3)
                TextField("title or transcript", text: $query)
                    .focused($findFocused)
                    .textFieldStyle(.plain)
                    .font(AppFont.text(13))
                    .foregroundStyle(AppColor.ink)
                    .tint(AppColor.accentOnLight)
                if !query.isEmpty {
                    TapButton { query = "" } label: {
                        Text("✕").uiLabel(11, color: AppColor.ink3)
                            .padding(6).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Clear search")

                }
            }
            Hairline()
        }
    }

    // MARK: - Rows

    private var listRows: some View {
        let rows = filtered
        // Plain VStack, deliberately: LazyVStack re-estimates row heights
        // whenever @Query re-fires (every chunk append during a run), which
        // made the scroll position wobble. The library is small; laziness
        // bought nothing and cost stability.
        return VStack(spacing: 0) {
            if rows.isEmpty {
                Text(!appliedQuery.isEmpty ? String(localized: "No matches for “\(appliedQuery)”")
                     : (selectedFolderID != nil || selectedTagID != nil || showArchive) ? String(localized: "Nothing here yet")
                     : String(localized: "No recordings yet · tap + Import"))
                    .uiLabel(10, color: AppColor.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(AppMetric.l)
            }
            ForEach(rows, id: \.id) { rec in
                TapButton {
                    selection = rec
                    // Space then plays the recording instead of typing in Find.
                    findFocused = false
                } label: {
                    recordingRow(rec, selected: selection?.id == rec.id)
                }
                .accessibilityLabel("\(rec.title), \(rec.startedAt.formatted(date: .abbreviated, time: .shortened)), \(formatDuration(rec.durationSeconds))")

                .contextMenu {
                    Button("Rename\u{2026}") { RecordingRename.prompt(rec) }
                    Button("Copy transcript") {
                        let lines = rec.segments.sorted { $0.startSeconds < $1.startSeconds }.map { seg in
                            SpeakerLabel.shown(seg.speakerName, key: seg.speaker).map { "\($0): \(seg.text)" } ?? seg.text
                        }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                    }
                    Divider()
                    Button("Reveal in Finder") {
                        let url = URL(fileURLWithPath: rec.audioPath)
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    if rec.folder?.isDictation != true {
                        if rec.isArchived {
                            Button("Restore from Archive") { _ = try? container.repository.restore([rec]) }
                        } else {
                            Button("Move to Archive") { archive(rec) }
                        }
                    }
                    Menu("Move to Folder…") {
                        // Dictation history is the dictation's own; filing a
                        // recording there hid it from All.
                        ForEach(allFolders.filter { $0.id != rec.folder?.id && !$0.isDictation }, id: \.id) { folder in
                            Button(folder.shownName) {
                                try? container.repository.move(rec, to: folder)
                            }
                        }
                        if rec.folder != nil {
                            Divider()
                            Button("Remove from Folder") {
                                try? container.repository.move(rec, to: nil)
                            }
                        }
                    }
                    if all.count > 1 {
                        Button("Merge with…") { mergeSourceID = rec.id }
                            .disabled(!mergingIDs.isEmpty || container.jobManager.isActive(rec.id))
                    }
                    Divider()
                    Button("Delete…", role: .destructive) { deleting = rec }
                        .disabled(mergingIDs.contains(rec.id))
                }
                HairlineSoft()
            }
        }
        .padding(.horizontal, AppMetric.sheetPadding)
        .sheet(isPresented: Binding(get: { mergeSourceID != nil }, set: { if !$0 { mergeSourceID = nil } })) {
            if let id = mergeSourceID, let source = all.first(where: { $0.id == id }) {
                MergePickerSheet(
                    source: Self.mergeCandidate(source),
                    sourceTitle: source.title,
                    candidates: mergeCandidates(for: source),
                    onMerge: { otherID in
                        mergeSourceID = nil
                        if let other = all.first(where: { $0.id == otherID }) { merge(source, other) }
                    },
                    onCancel: { mergeSourceID = nil })
            } else {
                // The recording went away while the picker was up (deleted,
                // merged elsewhere): close instead of an empty sheet.
                Color.clear.frame(width: 1, height: 1).onAppear { mergeSourceID = nil }
            }
        }
        .confirmationDialog("Delete “\(deleting?.title ?? "")”?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { rec in
            // Cleared first: the title reads `deleting?.title`, and a render
            // before the dialog's own dismissal read a deleted model.
            Button("Delete", role: .destructive) { deleting = nil; delete(rec) }
        } message: { _ in
            Text("The transcript, outputs and versions are removed from Transcriberr. The audio file stays on disk.")
        }
    }

    /// Every other recording, not just the ones the current filter shows;
    /// dictation history only when merging from a dictation.
    private func mergeCandidates(for source: Recording) -> [MergeCandidate] {
        let fromDictation = source.folder?.isDictation == true
        return all
            .filter { $0.id != source.id && ($0.folder?.isDictation != true || fromDictation)
                && (!$0.isArchived || source.isArchived) }
            .map(Self.mergeCandidate)
    }

    private static func mergeCandidate(_ r: Recording) -> MergeCandidate {
        MergeCandidate(id: r.id, title: r.title, endMillis: r.createdAtMillis, durationSeconds: r.durationSeconds)
    }

    private func merge(_ rec: Recording, _ other: Recording) {
        guard mergingIDs.isEmpty else { return }
        // Merge copies the lines as they stand: mid-run that is a partial
        // draft, and the merged recording would never get the finished one.
        guard !container.jobManager.isActive(rec.id), !container.jobManager.isActive(other.id) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "A transcription is still running")
            alert.informativeText = String(localized: "Merge these two when it has finished, so the merged recording gets the whole transcript.")
            alert.runModal()
            return
        }
        mergingIDs = [rec.id, other.id]
        Task { @MainActor in
            defer { mergingIDs = [] }
            do {
                let merged = try await container.repository.merge(rec, other)
                selection = merged
            } catch {
                AppLog.error("library", "merge failed: \(error.localizedDescription)")
                let alert = NSAlert()
                alert.messageText = String(localized: "Merge failed")
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    private func delete(_ rec: Recording) {
        // isDeleted resets after a save; the context is the reliable sign.
        guard rec.modelContext != nil, !mergingIDs.contains(rec.id), !container.joiningIDs.contains(rec.id) else { return }
        if selection?.id == rec.id { selection = nil }
        // A run in flight on this recording would keep
        // appending segments to a deleted model — stop it
        // first (JobManager also bails on its own if the
        // model vanishes, but don't make it find out the
        // hard way).
        container.jobManager.cancel(rec.id)
        // Delete through the VIEW's context — @Query observes
        // this context, and deleting a view-context object via
        // the repository's separate context is a no-op (the
        // row never disappeared).
        context.delete(rec)
        try? context.save()
        }

    private func recordingRow(_ rec: Recording, selected: Bool) -> some View {
        let started = rec.startedAt
        let isToday = Calendar.current.isDateInToday(started)

        return HStack(alignment: .top, spacing: AppMetric.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(timeOnly(started))
                    .font(AppFont.display(14, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(AppColor.ink)
                Text(dayOnly(started))
                    .uiLabel(9, color: AppColor.ink3)
            }
            .frame(width: 54, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text(rec.title)
                    .font(AppFont.text(15))
                    .foregroundStyle(AppColor.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    if let lang = rec.sourceLanguage, !lang.isEmpty {
                        Text(SettingsLanguageNames.name(lang)).uiLabel(9, color: AppColor.ink2)
                        Text("·").uiLabel(9, color: AppColor.ink3)
                    }
                    if rec.translateToEnglish {
                        Text("Translated").uiLabel(9, color: AppColor.ink2)
                        Text("·").uiLabel(9, color: AppColor.ink3)
                    }
                    if isToday {
                        Rectangle().fill(AppColor.accent).frame(width: 5, height: 5)
                        Text("Today").uiLabel(9, color: AppColor.accentOnLight)
                    }
                    if let folder = rec.folder {
                        Text("▸ \(folder.shownName)").uiLabel(9, color: AppColor.ink2)
                    }
                    ForEach(rec.tags.sorted { $0.name < $1.name }, id: \.id) { tag in
                        Text("#\(tag.name)").uiLabel(9, color: AppColor.ink3)
                    }
                    Spacer(minLength: 0)
                }
                // ~208 pt wide: with a folder and two tags each label would
                // wrap word by word. One line; the tail truncates.
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 3) {
                Text(formatDuration(rec.durationSeconds))
                    .font(AppFont.display(16, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(AppColor.ink)
                jobIndicator(for: rec)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? AppColor.accent.opacity(0.10) : Color.clear)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(selected ? AppColor.accent : Color.clear)
                .frame(width: 3)
        }
        .contentShape(Rectangle())
    }

    /// Small per-row status pill: pulses orange while the recording is being
    /// transcribed; red if the last job failed; nothing once successfully done.
    @ViewBuilder
    private func jobIndicator(for rec: Recording) -> some View {
        if let status = container.jobManager.statuses[rec.id] {
            if status.failed {
                Text("Failed").uiLabel(8, color: AppColor.statusError)
            } else if status.fraction < 1.0 {
                HStack(spacing: 4) {
                    PulseDot(diameter: 5)
                    Text("\(Int((status.fraction * 100).rounded()))%")
                        .uiLabel(8, color: AppColor.accentOnLight)
                        .monospacedDigit()
                }
            }
        }
    }

    // MARK: - Data

    private var filtered: [Recording] {
        // Folder → tag → search: search always operates within the active
        // folder/tag scope.
        // "All" means recordings: dictation history and the Archive have
        // their own places (see LibraryFilter).
        let rows = LibraryFilter.rows(all, folderID: selectedFolderID, showArchive: showArchive, tagID: selectedTagID)
        let q = appliedQuery.lowercased()
        guard !q.isEmpty else { return rows }
        return rows.filter { rec in
            // Same matching as the transcript fetch: "cafe" finds "café".
            rec.title.localizedStandardContains(q) || transcriptMatches.contains(rec.id)
        }
    }

    /// Everything except dictation history (see `Folder.isDictation`) and
    /// the Archive.
    private var library: [Recording] { LibraryFilter.library(all) }

    /// Archives a recording; the open pane closes when it was the one shown.
    private func archive(_ rec: Recording) {
        if (try? container.repository.archive([rec])) != nil, selection?.id == rec.id { selection = nil }
    }

    /// The recordings the sheet chose, by id.
    private func archive(ids: [UUID]) {
        let chosen = Set(ids)
        let old = library.filter { chosen.contains($0.id) }
        if (try? container.repository.archive(old)) != nil, let sel = selection, chosen.contains(sel.id) { selection = nil }
        archivingBefore = false
    }

    private func countSummary() -> String {
        switch library.count {
        case 0:
            if !LibraryFilter.archive(all).isEmpty { return String(localized: "Everything is in the Archive.") }
            return String(localized: "No recordings yet. Tap + Import or open the Record tab.")
        default: return String(localized: "\(library.count) recordings on disk.")
        }
    }

    // MARK: - Import

    private func importFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [
            .audio, .wav, .mp3, .mpeg4Audio,
            UTType("public.aiff-audio") ?? .audio,
            UTType("org.xiph.flac") ?? .audio,
            // Video: only the sound is imported, as .m4a.
            .movie, .mpeg4Movie, .quickTimeMovie,
        ]
        panel.prompt = String(localized: "Import", comment: "Open panel button: import audio files")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let picked = panel.urls
        // One at a time: each import reads the folder to pick a free name.
        Task { for src in picked { await performImport(src: src) } }
    }

    /// A movie file's sound written to `dest` as AAC in `.m4a`. Also used
    /// for an `.mp4` that holds only sound, since `.mp4` counts as a movie.
    private static func extractAudio(_ src: URL, to dest: URL) async throws {
        let asset = AVURLAsset(url: src)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "\(src.lastPathComponent) has no sound to transcribe."),
            ])
        }
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The sound of \(src.lastPathComponent) cannot be extracted."),
            ])
        }
        try await export.export(to: dest, as: .m4a)
    }

    private func performImport(src: URL) async {
        let isVideo = UTType(filenameExtension: src.pathExtension)?.conforms(to: .movie) == true
        let dir = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcriberr/Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Never overwrite on name collision: WhatsApp exports (and re-imports
        // of a same-named file) would silently replace an EARLIER recording's
        // audio on disk, leaving two library rows playing the same file.
        // Uniquify with " (n)" instead.
        // Uniqueness is on the BASE name, not the full file name: everything
        // downstream keys off the base — the .txt/.srt/.json sidecars
        // TranscriptExporter writes, the .mic/.sys stems, and the WAV→.m4a
        // transcode (which replaces an existing .m4a) — so importing
        // call.wav next to call.m4a would have the two rows overwrite each
        // other's transcript files and, on compression, audio. Compared
        // case-insensitively because the default APFS volume is.
        var dest = dir.appendingPathComponent(
            isVideo ? src.deletingPathExtension().appendingPathExtension("m4a").lastPathComponent : src.lastPathComponent)
        if src.path != dest.path {
            let base = src.deletingPathExtension().lastPathComponent
            let ext = isVideo ? "m4a" : src.pathExtension
            let takenBases = Set(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .map { ($0 as NSString).deletingPathExtension.lowercased() })
            var name = base
            var n = 2
            while takenBases.contains(name.lowercased()) {
                name = "\(base) (\(n))"
                n += 1
            }
            dest = dir.appendingPathComponent(ext.isEmpty ? name : "\(name).\(ext)")
        }

        // Picking a file that already sits in Recordings (one "Reveal in
        // Finder" away) would add a SECOND row on the very same audio —
        // and both rows would then overwrite each other's .txt/.srt/.json sidecars
        // through TranscriptExporter. Select the row that already owns the
        // file instead of cloning it.
        if src.path == dest.path, let existing = all.first(where: { $0.audioPath == dest.path }) {
            selection = existing
            return
        }

        do {
            if isVideo {
                try await Self.extractAudio(src, to: dest)
            } else if src.path != dest.path {
                // Copying a long recording is hundreds of megabytes; this
                // method is MainActor-isolated (it's a View method), so a
                // copy here would run on the main thread and freeze the window
                // until it finished.
                try await Task.detached(priority: .userInitiated) { [dest] in
                    try FileManager.default.copyItem(at: src, to: dest)
                }.value
            }
            let duration = await readDuration(of: dest)
            let title = src.deletingPathExtension().lastPathComponent
            let rec = Recording(
                title: title,
                audioPath: dest.path,
                durationSeconds: duration
            )
            // A plain file name may give way to a generated title.
            if TranscriptionJobManager.isPlainFileName(title) { rec.appTitle = title }
            // Importing while a folder is active files the recording there —
            // otherwise it lands unfiled and is invisible in the current view.
            if let folderID = selectedFolderID,
               let folder = allFolders.first(where: { $0.id == folderID }), !folder.isDictation {
                rec.folder = folder
            }
            try container.repository.save(rec)
            // An import is a Library recording: leave the Archive view so it shows.
            showArchive = false
            selection = rec
        } catch {
            importError = error.localizedDescription
        }
    }

    private func readDuration(of url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        let dur = try? await asset.load(.duration)
        guard let dur, dur.isValid, dur.seconds.isFinite else { return 0 }
        return dur.seconds
    }

    // MARK: - Formatting

    private func formatDuration(_ s: Double) -> String {
        let total = Int(s)
        let h = total / 3600
        let m = (total % 3600) / 60
        let sec = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%02d:%02d", m, sec)
    }

    private func formatHM(_ s: Double) -> String {
        let total = Int(s)
        let h = total / 3600
        let m = (total % 3600) / 60
        if h > 0 { return String(localized: "\(h)h\(m)m", comment: "Library metric: hours and minutes, abbreviated") }
        return String(localized: "\(m)m", comment: "Library metric: minutes, abbreviated")
    }

    private static let timeF: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let dayF: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM"
        return f
    }()
    private func timeOnly(_ d: Date) -> String { Self.timeF.string(from: d) }
    private func dayOnly(_ d: Date) -> String { Self.dayF.string(from: d) }
}

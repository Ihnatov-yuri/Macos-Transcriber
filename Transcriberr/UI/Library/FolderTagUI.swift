import SwiftUI
import SwiftData

// Folder + tag organization chrome for the Library and Detail screens.
// Small eyebrow labels, chips, hairlines — no system list/outline chrome.

// MARK: - FolderStrip

/// Wrap-layout chip row: All · one chip per folder (Name (count)) · + New.
/// Selection is owned by the parent; folder CRUD goes through the repository.
struct FolderStrip: View {
    let folders: [Folder]
    @Binding var selectedFolderID: UUID?
    /// The Archive view: every archived recording, whatever its folder.
    @Binding var showArchive: Bool
    let archivedCount: Int
    /// "Archive recordings before…" on the All chip.
    var onArchiveBefore: () -> Void = {}
    @Environment(AppContainer.self) private var container

    @State private var newFolderPrompt = false
    @State private var renamingFolder: Folder?
    @State private var folderName = ""
    @State private var organizeError: String?
    @State private var archivingFolder: Folder?

    var body: some View {
        FlowLayout(spacing: 8) {
            chip(label: String(localized: "All", comment: "Folder filter: every recording"),
                 selected: selectedFolderID == nil && !showArchive) {
                selectedFolderID = nil
                showArchive = false
            }
            .contextMenu {
                Button("Archive Recordings Before…") { onArchiveBefore() }
            }
            ForEach(folders.filter { !$0.isDictation }, id: \.id) { folder in
                // The archived ones are in the Archive, not in this count.
                chip(label: "\(folder.shownName) (\(folder.recordings.filter { !$0.isArchived }.count))",
                     selected: selectedFolderID == folder.id && !showArchive) {
                    showArchive = false
                    selectedFolderID = folder.id
                }
                .contextMenu {
                    Button("Move Folder to Archive…") { archivingFolder = folder }
                        .disabled(!folder.recordings.contains { !$0.isArchived })
                    Divider()
                    Button("Rename…") {
                        folderName = folder.name
                        renamingFolder = folder
                    }
                    Button("Delete Folder", role: .destructive) {
                        if selectedFolderID == folder.id { selectedFolderID = nil }
                        try? container.repository.deleteFolder(folder)
                    }
                }
            }
            chip(label: String(localized: "+ New", comment: "Folder filter: create a folder"), selected: false, muted: true) {
                folderName = ""
                newFolderPrompt = true
            }
            // Dictation history: out of "All", reachable here, set apart
            // at the end. No rename/delete menu — dictation looks it up by name.
            if let history = folders.first(where: \.isDictation) {
                chip(label: String(localized: "Dictation history (\(history.recordings.count))"),
                     selected: selectedFolderID == history.id && !showArchive,
                     muted: selectedFolderID != history.id || showArchive) {
                    showArchive = false
                    selectedFolderID = history.id
                }
            }
            // The Archive: set apart at the very end, there once it holds something.
            if archivedCount > 0 || showArchive {
                chip(label: String(localized: "Archive (\(archivedCount))", comment: "Folder filter: archived recordings, with their count"),
                     selected: showArchive, muted: !showArchive) {
                    selectedFolderID = nil
                    showArchive = true
                }
            }
        }
        .confirmationDialog("Move “\(archivingFolder?.shownName ?? "")” to the Archive?",
                            isPresented: Binding(get: { archivingFolder != nil }, set: { if !$0 { archivingFolder = nil } }),
                            titleVisibility: .visible, presenting: archivingFolder) { folder in
            Button("Move to Archive") {
                archivingFolder = nil
                if selectedFolderID == folder.id { selectedFolderID = nil }
                commit { try container.repository.archive(folder: folder) }
            }
        } message: { folder in
            Text("Its \(folder.recordings.filter { !$0.isArchived }.count) recordings leave the Library and Ask, and keep their folder and tags. Restore them from the Archive at any time.")
        }
        .alert("New Folder", isPresented: $newFolderPrompt) {
            TextField("Name", text: $folderName)
            Button("Create") { commit { try container.repository.createFolder(named: folderName) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Folder", isPresented: Binding(
            get: { renamingFolder != nil },
            set: { if !$0 { renamingFolder = nil } }
        )) {
            TextField("Name", text: $folderName)
            Button("Rename") {
                if let folder = renamingFolder {
                    commit { try container.repository.renameFolder(folder, to: folderName) }
                }
                renamingFolder = nil
            }
            Button("Cancel", role: .cancel) { renamingFolder = nil }
        }
        .alert("Folders", isPresented: Binding(
            get: { organizeError != nil },
            set: { if !$0 { organizeError = nil } }
        )) {
            Button("OK", role: .cancel) { organizeError = nil }
        } message: {
            Text(organizeError ?? "")
        }
    }

    private func commit(_ op: () throws -> some Any) {
        do { _ = try op() } catch { organizeError = error.localizedDescription }
    }

    private func chip(label: String, selected: Bool, muted: Bool = false,
                      action: @escaping () -> Void) -> some View {
        TapButton(action: action) {
            Text(label)
                .uiLabel(9, color: selected ? AppColor.accentOnLight
                                  : muted ? AppColor.ink3 : AppColor.ink)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(selected ? AppColor.accent.opacity(0.10) : Color.clear)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(selected ? AppColor.accent : AppColor.hair)
                        .frame(height: selected ? 2 : 1)
                }
        }
    }
}

// MARK: - TagFilterMenu

/// Compact `Tag: All ▾` menu — a chip-wrap of every tag would crowd the
/// 380 pt list column.
struct TagFilterMenu: View {
    let tags: [Tag]
    @Binding var selectedTagID: UUID?

    private var selectedName: String {
        tags.first { $0.id == selectedTagID }?.name ?? String(localized: "All", comment: "Tag filter: no tag selected")
    }

    var body: some View {
        Menu {
            Button("All") { selectedTagID = nil }
            Divider()
            ForEach(tags, id: \.id) { tag in
                Button("\(tag.name) (\(tag.recordings.filter { !$0.isArchived }.count))") { selectedTagID = tag.id }
            }
        } label: {
            Text("Tag: \(selectedName) ▾")
                .uiLabel(9, color: selectedTagID == nil ? AppColor.ink2 : AppColor.accentOnLight)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

// MARK: - TagEditorRow

/// Detail-screen tag editor: current tags as chips with ✕, plus an inline
/// "add tag…" field committing on return or comma.
struct TagEditorRow: View {
    let recording: Recording
    @Environment(AppContainer.self) private var container
    @State private var draft = ""

    var body: some View {
        FlowLayout(spacing: 8) {
            Text("Tags").uiLabel(9, color: AppColor.ink3)
            ForEach(recording.tags.sorted { $0.name < $1.name }, id: \.id) { tag in
                HStack(spacing: 5) {
                    Text(tag.name).uiLabel(9)
                    TapButton {
                        try? container.repository.removeTag(tag, from: recording)
                    } label: {
                        Text("✕").uiLabel(9, color: AppColor.ink3).accessibilityLabel("Remove tag")
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(AppColor.hair).frame(height: 1)
                }
            }
            TextField("add tag…", text: $draft)
                .textFieldStyle(.plain)
                .font(AppFont.text(11))
                .foregroundStyle(AppColor.ink)
                .tint(AppColor.accentOnLight)
                .frame(width: 90)
                .onSubmit { commitDraft() }
                .onChange(of: draft) { _, value in
                    if value.hasSuffix(",") {
                        draft = String(value.dropLast())
                        commitDraft()
                    }
                }
        }
        // The detail view is reused across recordings: a half-typed tag
        // must not be committed to the next recording selected.
        .onChange(of: recording.id) { _, _ in draft = "" }
    }

    private func commitDraft() {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        guard !name.isEmpty else { return }
        _ = try? container.repository.addTag(named: name, to: recording)
    }
}


// MARK: - ArchiveBeforeSheet

/// "Archive recordings before…": the Library recorded before a day the user
/// picks, for the stretch that belongs to a past job. Folders can be left
/// out (Interviews, Coaching), and the recordings in no folder are listed
/// to look through: nothing else says what they are.
struct ArchiveBeforeSheet: View {
    let candidates: [LibraryFilter.Candidate]
    var onArchive: ([UUID]) -> Void
    var onCancel: () -> Void

    static let keptKey = "archive.keepFolderNames"

    @State private var day = Calendar.current.startOfDay(for: Date())
    @State private var keepFolders: Set<UUID>
    @State private var includeUnfiled = true
    @State private var skipped: Set<UUID> = []

    init(candidates: [LibraryFilter.Candidate], onArchive: @escaping ([UUID]) -> Void, onCancel: @escaping () -> Void) {
        self.candidates = candidates
        self.onArchive = onArchive
        self.onCancel = onCancel
        // The folders left out last time stay left out.
        let kept = Set(UserDefaults.standard.stringArray(forKey: Self.keptKey) ?? [])
        _keepFolders = State(initialValue: Set(candidates.compactMap { c in
            c.folderID.flatMap { id in c.folderName.flatMap { kept.contains($0) ? id : nil } }
        }))
    }

    private var cutoff: Date { Calendar.current.startOfDay(for: day) }
    private var before: [LibraryFilter.Candidate] { candidates.filter { $0.date < cutoff } }
    private var chosen: [LibraryFilter.Candidate] {
        LibraryFilter.chosen(candidates, before: cutoff, keepFolders: keepFolders,
                             includeUnfiled: includeUnfiled, skipped: skipped)
    }
    private var folders: [(id: UUID, name: String, count: Int)] {
        var seen: [UUID: (name: String, count: Int)] = [:]
        for c in before { if let id = c.folderID { seen[id] = (c.folderName ?? "", (seen[id]?.count ?? 0) + 1) } }
        return seen.map { (id: $0.key, name: $0.value.name, count: $0.value.count) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private var unfiled: [LibraryFilter.Candidate] {
        before.filter { $0.folderID == nil }.sorted { $0.date > $1.date }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppMetric.m) {
            Text("Archive recordings before…").font(AppFont.display(18, weight: .semibold)).foregroundStyle(AppColor.ink)
            Text("Everything in the Library recorded before this day moves to the Archive. Folders and tags are kept, and each recording can be restored.")
                .font(AppFont.text(13)).foregroundStyle(AppColor.ink2)
                .fixedSize(horizontal: false, vertical: true)
            DatePicker("Before", selection: $day, displayedComponents: .date)
                .datePickerStyle(.field)
                .labelsHidden()
            if !folders.isEmpty || !unfiled.isEmpty {
                Text("Untick a folder to keep it in the Library.").uiLabel(9, color: AppColor.ink3)
                ForEach(folders, id: \.id) { folder in
                    Toggle("\(folder.name) (\(folder.count))", isOn: Binding(
                        get: { !keepFolders.contains(folder.id) },
                        set: { on in if on { keepFolders.remove(folder.id) } else { keepFolders.insert(folder.id) } }))
                        .toggleStyle(.checkbox)
                }
                if !unfiled.isEmpty {
                    Toggle("Not in a folder (\(unfiled.count))", isOn: $includeUnfiled).toggleStyle(.checkbox)
                    if includeUnfiled {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(unfiled) { c in
                                    Toggle(isOn: Binding(
                                        get: { !skipped.contains(c.id) },
                                        set: { on in if on { skipped.remove(c.id) } else { skipped.insert(c.id) } })) {
                                        Text("\(c.title) · \(c.date.formatted(date: .abbreviated, time: .omitted))")
                                            .font(AppFont.text(12)).foregroundStyle(AppColor.ink2).lineLimit(1)
                                    }
                                    .toggleStyle(.checkbox)
                                }
                            }
                        }
                        .frame(maxHeight: 160)
                        .padding(.leading, 18)
                    }
                }
            }
            Text("\(chosen.count) recordings will move.")
                .uiLabel(10, color: chosen.isEmpty ? AppColor.ink3 : AppColor.ink)
            HStack {
                Spacer()
                TapButton(action: onCancel) { LitButtonChrome(.ghost, compact: true) { Text("Cancel") } }
                TapButton(action: archive) {
                    LitButtonChrome(.primary, compact: true) { Text("Move to Archive") }
                }
                .opacity(chosen.isEmpty ? 0.45 : 1)
            }
        }
        .padding(AppMetric.xl)
        .frame(width: 440)
    }

    /// The folders to leave out next time: the ones left out now, and the ones
    /// remembered from before that this sheet did not show (a folder that is
    /// empty or archived today may be back tomorrow).
    static func remembered(previous: Set<String>, shown: Set<String>, kept: Set<String>) -> Set<String> {
        previous.subtracting(shown).union(kept)
    }

    private func archive() {
        guard !chosen.isEmpty else { return }
        let shown = Set(candidates.compactMap { $0.folderName })
        let kept = Set(candidates.compactMap { c in c.folderID.flatMap { keepFolders.contains($0) ? c.folderName : nil } })
        let previous = Set(UserDefaults.standard.stringArray(forKey: Self.keptKey) ?? [])
        UserDefaults.standard.set(Array(Self.remembered(previous: previous, shown: shown, kept: kept)), forKey: Self.keptKey)
        onArchive(chosen.map(\.id))
    }
}

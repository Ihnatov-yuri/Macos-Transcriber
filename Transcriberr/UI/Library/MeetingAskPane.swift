import SwiftUI
import SwiftData

/// One request at a time, kept in `AppContainer` so that the answer is
/// still there after opening a source or visiting another section. A request
/// is a question about the meetings, a request to file meetings into a
/// folder or under a tag, or a request to change a setting; `submit` tells
/// which. Filing and settings only ever propose: nothing changes until the
/// person confirms, and both can be undone.
@Observable
nonisolated final class MeetingAskSession: @unchecked Sendable {
    enum Phase: Equatable {
        case idle
        case thinking(String)
        case answered(MeetingAsk.Answer)
        case failed(String, message: String)
        /// Filing: reading the folder, then the proposal to tick through.
        case organizing(String)
        case proposal(OrganizeAsk.Proposal)
        case organized(OrganizeApply.Undo)
        case unorganized(count: Int, target: String)
        /// A request to change a setting, with the settings panel's own phases.
        case settings(SettingsAskPhase)
    }

    var isOpen = false
    /// The recordings ticked in the proposal.
    var ticked: Set<UUID> = []
    var question = ""
    var phase: Phase = .idle
    /// A source open in the detail pane.
    var opened: (id: UUID, at: Double)?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Sends the request where it belongs.
    @MainActor
    func submit(container: AppContainer, includeArchived: Bool) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let me = TranscriptionRunner.meName(UserDefaults.standard.string(forKey: "ui.myName"))
        let folders = ((try? container.repository.folders()) ?? []).map { (id: $0.id, name: $0.name) }
        let tags = ((try? container.repository.tags()) ?? []).map(\.name)
        switch OrganizeAsk.route(q, folders: folders, tags: tags) {
        case .organize(let target):
            organize(q, target: target, store: container.modelContainer, me: me)
        case .settings:
            askSettings(q, container: container)
        case .question:
            ask(store: container.modelContainer, factory: container.backendFactory, me: me, includeArchived: includeArchived)
        }
    }

    // MARK: Filing

    @MainActor
    func organize(_ q: String, target: OrganizeAsk.Target, store: ModelContainer, me: String) {
        task?.cancel()
        phase = .organizing(q)
        task = Task { @MainActor [weak self] in
            let facts: [OrganizeAsk.Fact]
            do {
                facts = try await Task.detached(priority: .userInitiated) {
                    try OrganizeAsk.facts(context: ModelContext(store))
                }.value
            } catch {
                guard !Task.isCancelled, let self, self.phase == .organizing(q) else { return }
                self.phase = .failed(q, message: error.localizedDescription)
                return
            }
            let proposal = OrganizeAsk.propose(facts: facts, target: target, me: me)
            guard !Task.isCancelled, let self, self.phase == .organizing(q) else { return }
            self.ticked = Set(proposal.items.filter(\.strong).map(\.id))
            self.phase = .proposal(proposal)
            AppLog.info("ask", "organize \(target.name): \(proposal.items.count) proposed, \(proposal.items.filter(\.strong).count) strong, learned from \(proposal.members)")
        }
    }

    @MainActor
    func applyOrganize(_ proposal: OrganizeAsk.Proposal, repository: RecordingRepository) {
        let ids = proposal.items.map(\.id).filter(ticked.contains)
        do {
            let undo = try OrganizeApply.apply(ids, target: proposal.target, repository: repository)
            AppLog.info("ask", "organize applied: \(undo.count) into \(proposal.target.name)")
            phase = .organized(undo)
        } catch {
            phase = .failed(question, message: error.localizedDescription)
        }
    }

    @MainActor
    func undoOrganize(_ undo: OrganizeApply.Undo, repository: RecordingRepository) {
        do {
            let n = try OrganizeApply.undo(undo, repository: repository)
            AppLog.info("ask", "organize undone: \(n) from \(undo.target.name)")
            phase = .unorganized(count: n, target: undo.target.name)
        } catch {
            phase = .failed(question, message: error.localizedDescription)
        }
    }

    // MARK: Settings

    @MainActor
    private func askSettings(_ request: String, container: AppContainer) {
        task?.cancel()
        let stores = SettingsStores(container: container)
        let model = OnDeviceSettingsAskModel(factory: container.backendFactory)
        phase = .settings(.thinking(request: request))
        task = Task { @MainActor [weak self] in
            let next: SettingsAskPhase
            do {
                next = .proposal(request: request, try await SettingsAsk.ask(request, stores: stores, model: model))
            } catch is CancellationError {
                return
            } catch {
                next = .failed(request: request, message: error.localizedDescription)
            }
            guard !Task.isCancelled, let self, self.phase == .settings(.thinking(request: request)) else { return }
            self.phase = .settings(next)
        }
    }

    @MainActor
    func applySettings(_ changes: [SettingChange], container: AppContainer) {
        let snapshot = SettingsAsk.apply(changes, stores: SettingsStores(container: container))
        AppLog.info("settings", "ask applied: \(changes.map(\.summary).joined(separator: "; "))")
        phase = .settings(.applied(changes, snapshot))
        question = ""
    }

    @MainActor
    func undoSettings(_ snapshot: SettingsAsk.Snapshot, container: AppContainer) {
        guard case .settings(.applied(let changes, _)) = phase else { return }
        SettingsAsk.undo(snapshot, stores: SettingsStores(container: container))
        AppLog.info("settings", "ask undone: \(changes.map(\.key).joined(separator: ", "))")
        phase = .settings(.undone(changes))
    }

    @MainActor
    func dismiss() { cancel() }

    @MainActor
    func ask(store: ModelContainer, factory: BackendFactory, me: String, includeArchived: Bool = false) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        task?.cancel()
        phase = .thinking(q)
        let model = OnDeviceMeetingAskModel(factory: factory)
        task = Task { @MainActor [weak self] in
            let next: Phase
            do {
                let lines = try await Task.detached(priority: .userInitiated) {
                    try MeetingAsk.lines(context: ModelContext(store), includeArchived: includeArchived)
                }.value
                let answer = try await MeetingAsk.ask(q, lines: lines, me: me, model: model)
                next = .answered(answer)
                AppLog.info("ask", "\(lines.count) lines, \(answer.cited.count) cited, found=\(answer.found)")
            } catch is CancellationError {
                return
            } catch {
                next = .failed(q, message: error.localizedDescription)
            }
            guard !Task.isCancelled, let self, self.phase == .thinking(q) else { return }
            self.phase = next
        }
    }

    @MainActor
    func cancel() {
        task?.cancel()
        task = nil
        phase = .idle
    }
}

/// The right-hand pane of the Library while asking. Find, in the list on
/// the left, stays what it was and works alongside it.
struct MeetingAskPane: View {
    @Bindable var ask: MeetingAskSession
    /// Whether the Archive holds anything: only then is the switch shown.
    var hasArchive = false
    /// A folder of the Library to use in the filing example (nil: no example).
    var exampleFolder: String?
    @AppStorage(MeetingAskPane.includeArchiveKey) private var includeArchive = false
    static let includeArchiveKey = "ask.includeArchive"
    var onSubmit: () -> Void
    var onOpen: (MeetingAsk.Source) -> Void
    var onClose: () -> Void
    var onOpenRecording: (UUID) -> Void = { _ in }
    var onApplyOrganize: (OrganizeAsk.Proposal) -> Void = { _ in }
    var onUndoOrganize: (OrganizeApply.Undo) -> Void = { _ in }
    var onApplySettings: ([SettingChange]) -> Void = { _ in }
    var onUndoSettings: (SettingsAsk.Snapshot) -> Void = { _ in }

    @FocusState private var focused: Bool

    private var isThinking: Bool {
        switch ask.phase {
        case .thinking, .organizing, .settings(.thinking): true
        default: false
        }
    }
    private var canAsk: Bool {
        !isThinking && !ask.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Sheet {
            ScrollView {
                VStack(alignment: .leading, spacing: AppMetric.l) {
                    header
                    field
                    if hasArchive {
                        Toggle("Include the Archive", isOn: $includeArchive)
                            .toggleStyle(.checkbox)
                            .font(AppFont.text(12)).foregroundStyle(AppColor.ink2)
                    }
                    content
                }
                .padding(AppMetric.xl)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear { focused = true }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Ask").font(AppFont.display(22, weight: .semibold)).foregroundStyle(AppColor.ink)
                Text("Answered on this Mac by the on-device text model, from your transcripts. Nothing leaves it.")
                    .font(AppFont.text(13)).foregroundStyle(AppColor.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: AppMetric.m)
            TapButton(action: onClose) {
                LitButtonChrome(.ghost, compact: true) { Text("Close") }
            }
        }
    }

    private var field: some View {
        HStack(spacing: AppMetric.s) {
            TextField("Ask a question, file meetings, or change a setting", text: $ask.question)
                .textFieldStyle(.plain)
                .font(AppFont.text(15))
                .foregroundStyle(AppColor.ink)
                .tint(AppColor.accentOnLight)
                .focused($focused)
                .onSubmit { if canAsk { onSubmit() } }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: AppMetric.radiusSm).fill(AppColor.base))
                .overlay(RoundedRectangle(cornerRadius: AppMetric.radiusSm).stroke(AppColor.hairStrong, lineWidth: 1))
                .accessibilityLabel("Question or request about your meetings")
            TapButton(action: { if canAsk { onSubmit() } }) {
                LitButtonChrome(.primary, compact: true) {
                    Label("Ask", systemImage: "sparkles").labelStyle(.titleAndIcon)
                }
            }
            .opacity(canAsk ? 1 : 0.45)
            .accessibilityLabel("Ask")
        }
    }

    @ViewBuilder private var content: some View {
        switch ask.phase {
        case .idle:
            examples
        case .organizing(let request):
            HStack(spacing: AppMetric.s) {
                ProgressView().controlSize(.small)
                Text("Reading \u{201C}\(request)\u{201D}: who is heard in that folder, and who was invited to it.")
                    .font(AppFont.text(13)).foregroundStyle(AppColor.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                TapButton(action: { ask.cancel() }) {
                    LitButtonChrome(.ghost, compact: true) { Text("Cancel") }
                }
            }
        case .proposal(let proposal):
            OrganizeProposalView(proposal: proposal, ticked: $ask.ticked,
                                 onApply: { onApplyOrganize(proposal) }, onCancel: { ask.cancel() },
                                 onOpen: onOpenRecording)
        case .organized(let undo):
            organizedNote(undo)
        case .unorganized(let count, let target):
            HStack(spacing: AppMetric.s) {
                Text("Put back \(count) recordings: they are no longer in \(target).")
                    .font(AppFont.text(13)).foregroundStyle(AppColor.ink2)
                Spacer(minLength: 0)
                TapButton(action: { ask.cancel() }) { LitButtonChrome(.ghost, compact: true) { Text("Done") } }
            }
        case .settings(let settingsPhase):
            SettingsAskPanel(phase: settingsPhase, onApply: onApplySettings, onUndo: onUndoSettings,
                             onDismiss: { ask.dismiss() })
        case .thinking:
            HStack(spacing: AppMetric.s) {
                ProgressView().controlSize(.small)
                Text("Searching your transcripts and reading the best passages. The first question of the day takes up to a minute while the model loads.")
                    .font(AppFont.text(13)).foregroundStyle(AppColor.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                TapButton(action: { ask.cancel() }) {
                    LitButtonChrome(.ghost, compact: true) { Text("Cancel") }
                }
            }
        case .failed(_, let message):
            Text("That didn't work: \(message)")
                .font(AppFont.text(14)).foregroundStyle(AppColor.ink)
                .fixedSize(horizontal: false, vertical: true)
        case .answered(let answer):
            answered(answer)
        }
    }

    /// What to type: each line fills the field, to edit and send.
    private var examples: some View {
        VStack(alignment: .leading, spacing: AppMetric.m) {
            Text("Ask in English, Ukrainian or Dutch, about any recording. Every claim in the answer links to the moment it was said. To find a word or a title, use Find on the left.")
                .font(AppFont.text(13)).foregroundStyle(AppColor.ink3)
                .fixedSize(horizontal: false, vertical: true)
            exampleGroup(String(localized: "Ask about your meetings"), [
                String(localized: "What did we decide about pricing?"),
                String(localized: "Which meetings mentioned the budget?"),
            ])
            if let folder = exampleFolder {
                exampleGroup(String(localized: "File meetings"), [
                    String(localized: "Put the missing meetings in \(folder)"),
                ])
            }
            exampleGroup(String(localized: "Change a setting"), [
                String(localized: "Turn off the echo filter"),
            ])
            Text("Filing and settings show what they would change, with the reasons, and nothing changes until you confirm. You can undo it afterwards. Meetings in other folders and in the Archive are never moved.")
                .font(AppFont.text(12)).foregroundStyle(AppColor.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func exampleGroup(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).uiLabel(11, color: AppColor.ink2)
            ForEach(lines, id: \.self) { line in
                TapButton(action: { ask.question = line; focused = true }) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AppColor.accentOnLight)
                            .accessibilityHidden(true)
                        Text("\u{201C}\(line)\u{201D}")
                            .font(AppFont.text(14)).foregroundStyle(AppColor.ink)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .help("Puts this in the box above. Edit it, then press Ask.")
                .accessibilityLabel(line)
            }
        }
    }

    private func organizedNote(_ undo: OrganizeApply.Undo) -> some View {
        VStack(alignment: .leading, spacing: AppMetric.s) {
            Group {
                switch undo.target {
                case .folder(_, let name): Text("Moved \(undo.count) recordings into \(name).")
                case .tag(let name): Text("Tagged \(undo.count) recordings with \(name).")
                }
            }
            .font(AppFont.text(14, weight: .semibold)).foregroundStyle(AppColor.ink)
            if undo.skipped > 0 {
                Text("\(undo.skipped) were left alone because they had been filed or archived since.")
                    .font(AppFont.text(12)).foregroundStyle(AppColor.ink3)
            }
            HStack(spacing: AppMetric.s) {
                TapButton { onUndoOrganize(undo) } label: {
                    LitButtonChrome(.secondary, compact: true) { Text("Undo") }
                }
                TapButton(action: { ask.cancel() }) { LitButtonChrome(.ghost, compact: true) { Text("Done") } }
            }
        }
    }

    @ViewBuilder private func answered(_ answer: MeetingAsk.Answer) -> some View {
        if answer.widened {
            Text("Nothing matched inside those dates, so this looked through every recording.")
                .font(AppFont.text(12)).foregroundStyle(AppColor.ink3)
        }
        if answer.found {
            Text(Self.linked(answer.text))
                .font(AppFont.text(16))
                .foregroundStyle(AppColor.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.openURL, OpenURLAction { url in
                    if let n = url.host.flatMap(Int.init), let s = answer.cited.first(where: { $0.number == n }) { onOpen(s) }
                    return .handled
                })
            sources(String(localized: "Where this comes from"), answer.cited, numbered: true)
        } else {
            Text("Your recordings don't answer this.")
                .font(AppFont.text(16)).foregroundStyle(AppColor.ink)
            if !answer.nearby.isEmpty { sources(String(localized: "Closest passages"), answer.nearby, numbered: false) }
        }
    }

    private func sources(_ title: String, _ list: [MeetingAsk.Source], numbered: Bool) -> some View {
        VStack(alignment: .leading, spacing: AppMetric.s) {
            Text(title).uiLabel(11, color: AppColor.ink2)
            ForEach(list) { source in
                TapButton(action: { onOpen(source) }) {
                    HStack(alignment: .top, spacing: AppMetric.s) {
                        if numbered {
                            Text("\(source.number)").uiLabel(11, color: AppColor.accentOnLight).frame(width: 16, alignment: .leading)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.passage.title).font(AppFont.text(14, weight: .medium)).foregroundStyle(AppColor.ink)
                            Text("\(Self.dateLabel(source.passage.date)) · \(Self.clock(source.passage.start))")
                                .uiLabel(10, color: AppColor.ink3)
                            Text(source.passage.text.replacingOccurrences(of: "\n", with: " "))
                                .font(AppFont.text(12)).foregroundStyle(AppColor.ink3)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Open \(source.passage.title) at \(Self.clock(source.passage.start))")
            }
        }
    }

    /// `[3]` as a tappable mark in the running text.
    static func linked(_ text: String) -> AttributedString {
        var out = AttributedString()
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") {
            // "[music]" stays as text; the citations after it stay links.
            guard let n = Int(rest[rest.index(after: open)..<close]) else {
                out += AttributedString(String(rest[...close]))
                rest = rest[rest.index(after: close)...]
                continue
            }
            out += AttributedString(String(rest[..<open]))
            var mark = AttributedString(" \(n)")
            mark.link = URL(string: "ask://\(n)")
            mark.foregroundColor = AppColor.accentOnLight
            out += mark
            rest = rest[rest.index(after: close)...]
        }
        return out + AttributedString(String(rest))
    }

    static func clock(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func dateLabel(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }
}


/// The recordings Ask would file, each with the reasons, ticked or not.
struct OrganizeProposalView: View {
    let proposal: OrganizeAsk.Proposal
    @Binding var ticked: Set<UUID>
    var onApply: () -> Void
    var onCancel: () -> Void
    var onOpen: (UUID) -> Void

    private var verb: Text {
        let n = ticked.count
        switch proposal.target {
        case .folder(_, let name): return Text("Move \(n) to \(name)")
        case .tag(let name): return Text("Tag \(n) with \(name)")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppMetric.m) {
            if proposal.items.isEmpty {
                Text("Nothing outside \(proposal.target.name) looks like it belongs there.")
                    .font(AppFont.text(16)).foregroundStyle(AppColor.ink)
                basis
                TapButton(action: onCancel) { LitButtonChrome(.secondary, compact: true) { Text("Dismiss") } }
            } else {
                Text("\(proposal.items.count) recordings look like they belong in \(proposal.target.name)")
                    .font(AppFont.text(16, weight: .semibold)).foregroundStyle(AppColor.ink)
                basis
                HStack(spacing: AppMetric.s) {
                    TapButton { ticked = Set(proposal.items.map(\.id)) } label: {
                        LitButtonChrome(.ghost, compact: true) { Text("Tick all") }
                    }
                    TapButton { ticked = [] } label: {
                        LitButtonChrome(.ghost, compact: true) { Text("Tick none") }
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(proposal.items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { HairlineSoft() }
                        row(item)
                    }
                }
                HStack(spacing: AppMetric.s) {
                    TapButton(action: { if !ticked.isEmpty { onApply() } }) {
                        LitButtonChrome(.primary, compact: true) { verb }
                    }
                    .opacity(ticked.isEmpty ? 0.45 : 1)
                    TapButton(action: onCancel) { LitButtonChrome(.secondary, compact: true) { Text("Cancel") } }
                }
            }
        }
    }

    /// What was learned from the folder, so the list can be judged.
    private var basis: some View {
        VStack(alignment: .leading, spacing: 4) {
            if proposal.members == 0 {
                Text("\(proposal.target.name) holds no recordings yet, so there is nothing to compare with.")
            } else {
                Text("Compared with the \(proposal.members) recordings already there.")
                if !proposal.people.isEmpty { Text("Voices only heard there: \(proposal.people.formatted(.list(type: .and))).") }
                if !proposal.domains.isEmpty { Text("Invites only from there: \(proposal.domains.formatted(.list(type: .and))).") }
                if proposal.inOtherFolders > 0 { Text("\(proposal.inOtherFolders) more match but are in other folders, so they are left alone.") }
            }
        }
        .font(AppFont.text(12)).foregroundStyle(AppColor.ink3)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ item: OrganizeAsk.Item) -> some View {
        HStack(alignment: .top, spacing: AppMetric.s) {
            Toggle("", isOn: Binding(get: { ticked.contains(item.id) },
                                     set: { if $0 { ticked.insert(item.id) } else { ticked.remove(item.id) } }))
                .toggleStyle(.checkbox).labelsHidden()
                .accessibilityLabel(item.title)
            TapButton(action: { onOpen(item.id) }) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(AppFont.text(14, weight: .medium)).foregroundStyle(AppColor.ink)
                    Text(item.date.formatted(date: .abbreviated, time: .omitted)).uiLabel(10, color: AppColor.ink3)
                    Text(Self.reasons(item)).font(AppFont.text(12)).foregroundStyle(AppColor.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Open \(item.title)")
        }
        .padding(.vertical, 6)
    }

    /// "Heard: Len, Rado. Invited: blits.ai. Only one sign, so not ticked."
    static func reasons(_ item: OrganizeAsk.Item) -> String {
        let heard = item.evidence.filter { $0.kind == .voice }.map(\.value)
        let invited = item.evidence.filter { $0.kind == .domain }.map(\.value)
        var parts: [String] = []
        if !heard.isEmpty { parts.append(String(localized: "Heard: \(heard.formatted(.list(type: .and)))", comment: "Reason a meeting is proposed for a folder: voices heard in it")) }
        if !invited.isEmpty { parts.append(String(localized: "Invited: \(invited.formatted(.list(type: .and)))", comment: "Reason a meeting is proposed for a folder: companies on the invite")) }
        if !item.strong { parts.append(String(localized: "Only one sign, so not ticked.", comment: "A proposed meeting with a single reason is left unticked")) }
        if let folder = item.currentFolder { parts.append(String(localized: "Now in \(folder).", comment: "The folder a proposed meeting is in now")) }
        return parts.joined(separator: " ")
    }
}

import AppKit
import SwiftUI

/// Top-level shell. Fixed-width sidebar on the left + adaptive detail pane
/// on the right. No NavigationSplitView — that gave us draggable dividers
/// and double-nesting problems. A plain `HStack` keeps the sidebar
/// non-resizable and ensures every section button is reliably hittable.
struct AppShell: View {
    enum Section: String, CaseIterable, Identifiable, Hashable {
        case record, library, people, dictate, settings
        var id: String { rawValue }
        var label: String {
            switch self {
            case .record:   return String(localized: "Record", comment: "Sidebar section: start recordings")
            case .library:  return String(localized: "Library")
            case .people:   return String(localized: "People")
            case .dictate:  return String(localized: "Dictate", comment: "Sidebar section: dictation")
            case .settings: return String(localized: "Settings")
            }
        }
        var index: Int {
            switch self {
            case .record:   return 2
            case .library:  return 1
            case .people:   return 3
            case .dictate:  return 4
            case .settings: return 5
            }
        }
    }

    @Environment(AppContainer.self) private var container
    @State private var section: Section = .library
    /// The app's one Record screen model (owned by the container) — see
    /// RecordView.model for why a view-scoped one lost in-flight recordings.
    @State private var recordModel: RecordModel?
    private let sidebarWidth: CGFloat = 200

    @State private var askUpdateConsent = false
    @State private var askTextModel = false
    /// Asked once, when no text model is installed: summaries, titles,
    /// briefs and Super's rulings need one.
    @AppStorage("textModel.prompted") private var textModelPrompted = false
    /// A recording a crash cut short: carry on with it?
    @State private var resumeOffer: InterruptedRecording?

    var body: some View {
        shell
            .onChange(of: container.dictatePaneRequested) { _, _ in section = .dictate }
            .onChange(of: container.settingsPaneRequested) { _, _ in
                section = .settings
                container.settingsPanePending = false
            }
            .onAppear {
                if container.settingsPanePending {
                    section = .settings
                    container.settingsPanePending = false
                }
            }
            .onChange(of: container.modelsPaneRequested) { _, _ in section = .settings }
            .onChange(of: container.peoplePaneRequested) { _, _ in section = .people }
            .onChange(of: container.libraryAskRequested) { _, _ in section = .library }
            .task {
                // A beat after the window settles, once, until answered.
                guard container.updates.needsConsent else { return }
                try? await Task.sleep(for: .seconds(1.5))
                while resumeOffer != nil { try? await Task.sleep(for: .seconds(1)) }
                askUpdateConsent = container.updates.needsConsent
            }
            .task {
                // Not in a self-test copy: it shares the user's preferences,
                // and would mark the question as asked for the real app.
                guard !AppContainer.isTestHost, !textModelPrompted, !ModelCatalog.anyInstalled else { return }
                try? await Task.sleep(for: .seconds(2))
                // The update question, when there is one, goes first.
                while askUpdateConsent || resumeOffer != nil { try? await Task.sleep(for: .seconds(1)) }
                askTextModel = !ModelCatalog.anyInstalled
            }
            .task(id: container.interruptedRecording?.id) {
                // Found by the launch repair, a moment after the window
                // opens. One question at a time.
                guard let offer = container.interruptedRecording else { return }
                while askUpdateConsent || askTextModel { try? await Task.sleep(for: .seconds(1)) }
                resumeOffer = offer
            }
            .alert(resumeOffer?.isMeeting == true ? String(localized: "Continue the meeting?") : String(localized: "Continue the recording?"),
                   isPresented: Binding(get: { resumeOffer != nil },
                                        set: { if !$0 { resumeOffer = nil; container.interruptedRecording = nil } }),
                   presenting: resumeOffer) { offer in
                Button("Continue Recording") {
                    container.requestContinuation(offer)
                    section = .record
                }
                Button("Transcribe It") {
                    container.interruptedRecording = nil
                    RecordModel.transcribeRecovered(offer, container: container)
                }
                Button("Keep It As It Is", role: .cancel) { container.interruptedRecording = nil }
            } message: { offer in
                Text(RecordingResume.message(offer))
            }
            .alert("Download a text model", isPresented: $askTextModel) {
                Button("Open Models") {
                    textModelPrompted = true
                    container.requestModelsPane()
                }
                Button("Later", role: .cancel) { textModelPrompted = true }
            } message: {
                Text("Summaries, titles, person briefs, dictation polish and Super's rulings run on a text model on this Mac. Transcription works without one. Settings → Models compares the three and downloads the one you pick (5 to 16 GB).")
            }
            .alert("Check for new versions?", isPresented: $askUpdateConsent) {
                Button("Check once a day") { container.updates.answerConsent(true) }
                Button("Not now", role: .cancel) { container.updates.answerConsent(false) }
            } message: {
                Text(UpdateChecker.consentExplanation)
            }
    }

    private var shell: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: sidebarWidth)
                .background(AppColor.baseDeep)

            Rectangle().fill(AppColor.hair).frame(width: 1)

            Group {
                switch section {
                case .record:
                    if let recordModel {
                        RecordView(model: recordModel)
                    } else {
                        Sheet { ProgressView().padding() }
                    }
                case .library:  LibraryView()
                case .people:   PeopleView()
                case .dictate:  DictationView()
                case .settings: SettingsScreen()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppColor.base)
        }
        .background(AppColor.base)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // File → New Recording (⌘N): bring the Record section forward;
        // RecordView picks up the pending request and starts recording.
        .onChange(of: container.newRecordingRequested) { _, _ in
            section = .record
        }
        .task {
            if recordModel == nil { recordModel = container.recordModel }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer().frame(height: 36)   // leaves room for the traffic lights

            HStack(alignment: .lastTextBaseline, spacing: 6) {
                Text("transcriberr")
                    .font(AppFont.display(20, weight: .semibold))
                    .tracking(0.1)
                    .foregroundStyle(AppColor.ink)
                Circle()
                    .fill(AppColor.accent)
                    .frame(width: 7, height: 7)
                    .offset(y: -2)
                Spacer()
            }
            .padding(.horizontal, AppMetric.l)
            .padding(.bottom, 20)

            InkRule()

            ForEach(Section.allCases) { s in
                sidebarRow(s)
                HairlineSoft()
            }

            Spacer(minLength: 0)

            if let release = container.updates.pendingNotice {
                HairlineSoft()
                updateNotice(release)
            }

            HairlineSoft()
            HStack {
                Text(Bundle.versionBadge).uiLabel(9, color: AppColor.ink3)
                Spacer()
            }
            .padding(.horizontal, AppMetric.l)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// A newer release is out. Update installs it (signed releases only),
    /// What's new opens its GitHub page, × hides this version.
    private func updateNotice(_ release: UpdateChecker.Release) -> some View {
        let phase = container.updates.installer.phase
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Circle().fill(AppColor.accent).frame(width: 6, height: 6)
                Text("Version \(release.version) is out").uiLabel(11)
                Spacer()
                if !phase.isWorking {
                    TapButton { container.updates.skippedVersion = release.version } label: {
                        Text("×").uiLabel(12, color: AppColor.ink3).accessibilityLabel("Hide this update")
                    }
                    .help("Hide until the next version")
                }
            }
            switch phase {
            case .downloading, .verifying, .relaunching:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(phase == .downloading ? String(localized: "Downloading…") : phase == .verifying ? String(localized: "Checking signature…") : String(localized: "Reopening…"))
                        .font(AppFont.text(12)).foregroundStyle(AppColor.ink2)
                }
            default:
                HStack(spacing: 6) {
                    if release.installable {
                        TapButton { container.installUpdate(release) } label: {
                            LitButtonChrome(.accent, compact: true) { Text("Update", comment: "Sidebar button: install the new version") }
                        }
                    }
                    TapButton { NSWorkspace.shared.open(release.pageURL) } label: {
                        LitButtonChrome(.ghost, compact: true) { Text("What's new…") }
                    }
                }
                if case .failed(let why) = phase {
                    Text(why).font(AppFont.text(11)).foregroundStyle(AppColor.statusWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, AppMetric.l)
        .padding(.vertical, 12)
    }

    private func sidebarRow(_ s: Section) -> some View {
        TapButton {
            section = s
        } label: {
            HStack(alignment: .center, spacing: AppMetric.s) {
                Text(String(format: "%02d", s.index))
                    .uiLabel(11, color: section == s ? AppColor.accentOnLight : AppColor.ink3)
                Text(s.label)
                    .uiLabel(11, color: section == s ? AppColor.ink : AppColor.ink2)
                Spacer()
                if section == s {
                    Rectangle().fill(AppColor.accent).frame(width: 3, height: 16)
                }
            }
            .padding(.horizontal, AppMetric.l)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(section == s ? AppColor.base : Color.clear)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(s.label)

    }
}


extension Bundle {
    /// "V1·5·1 / MACOS" — always the real bundle version, so the sidebar
    /// badge can never lie about which build is running.
    static var versionBadge: String {
        let v = main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        return "V\(v.replacingOccurrences(of: ".", with: "·")) / macOS"
    }
}

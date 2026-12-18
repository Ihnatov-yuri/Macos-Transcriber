import SwiftUI
import SwiftData
import AppKit
import Carbon

@main
struct TranscriberrApp: App {
    @State private var container: AppContainer
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // One window: the system's tab items in the View menu do nothing here.
        NSWindow.allowsAutomaticWindowTabbing = false
        FontLoader.registerBundledFonts()
        AppLog.bootBanner()
        // Freezes met in real use go to the log, for the field report.
        if !AppContainer.isTestHost, ProcessInfo.processInfo.environment["TRANSCRIBERR_SELFTEST"] == nil {
            HangWatch.shared.start()
        }
        AppLog.info("app", "log file: \(AppLog.logFileURL.path)")
        WhisperModel.migrateSettings()
        // Transcript backups are written off the caller's thread; make
        // sure a quit waits for whatever is still in that queue.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in BackupService.flush() }
        _container = State(initialValue: AppContainer())
        // The Transcriberr Microphone, when it is on: calls can use it from
        // launch, not only once a meeting records.
        if !AppContainer.isTestHost { VirtualMicrophone.shared.refresh() }
        if AppContainer.selfTest == "dictedit" { DictationSelfTest.start() }
        else if AppContainer.selfTest != nil { MeetingSelfTest.start() }
    }

    var body: some Scene {
        WindowGroup(id: OpenSettingsItem.mainWindowID) {
            AppShell()
                .onOpenURL { url in container.dictation.handle(url: url) }
                .environment(container)
                .modelContainer(container.modelContainer)
                .frame(minWidth: 980, minHeight: 640)
                .background(AppColor.base.ignoresSafeArea())
                .preferredColorScheme(.light)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        // Without a default size the first launch opens at the 980×640
        // minimum, where the detail pane is 398 pt wide; the layout breathes
        // from ~1250 pt up.
        .defaultSize(width: 1320, height: 860)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Transcriberr") { Self.showAbout() }
                Button("Check for Updates…") {
                    let updates = container.updates
                    Task { @MainActor in Self.showUpdateResult(await updates.check(), container: container) }
                }
            }
            // The one Settings: in the window, with search and Normal/Advanced.
            CommandGroup(replacing: .appSettings) {
                OpenSettingsItem(container: container)
                    .keyboardShortcut(",")
            }
            CommandGroup(replacing: .help) {
                Button("Transcriberr on the Web") {
                    if let url = URL(string: "https://ihnatov.nl/transcriber/macos") { NSWorkspace.shared.open(url) }
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Recording") { container.requestNewRecording() }
                    .keyboardShortcut("n")
                Button("Delete Recording…") { container.requestDeleteRecording() }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(container.librarySelection == nil)
            }
            CommandMenu("Dictation") {
                Button(container.dictation.phase == .listening ? "Stop Dictation" : "Start Dictation") {
                    container.dictation.toggleFromMenu()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                Button("Cancel Dictation") { container.dictation.cancel() }
                    .disabled(container.dictation.phase != .listening)
                Divider()
                Button("Show Dictate Screen") {
                    NSApp.activate(ignoringOtherApps: true)
                    container.requestDictatePane()
                }
            }
        }

        // Menu bar presence so dictation is reachable without the window.
        MenuBarExtra(isInserted: Binding(
            get: { container.dictationSettings.showMenuBar },
            set: { container.dictationSettings.showMenuBar = $0 }
        )) {
            DictationMenu(container: container)
        } label: {
            DictationMenuBarLabel(controller: container.dictation)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView()
                .environment(container)
                // People → Add person lists recordings with @Query: without
                // the store here that sheet has no container to read.
                .modelContainer(container.modelContainer)
                .frame(minWidth: 560, minHeight: 480)
                // The palette is light-only, like the main window's: left to
                // follow a dark system appearance, this window draws dark
                // grey and dark red text on a dark background.
                .background(AppColor.base.ignoresSafeArea())
                .preferredColorScheme(.light)
        }
    }

    /// Result of a manual check from the app menu.
    @MainActor
    private static func showUpdateResult(_ status: UpdateChecker.Status, container: AppContainer) {
        let alert = NSAlert()
        switch status {
        case .available(let r):
            alert.messageText = String(localized: "Transcriberr \(r.version) is available")
            alert.informativeText = r.title.isEmpty ? String(localized: "The release page has the download and what changed.") : r.title
            if r.installable { alert.addButton(withTitle: String(localized: "Update Now")) }
            alert.addButton(withTitle: String(localized: "What's New…"))
            alert.addButton(withTitle: String(localized: "Later", comment: "Update alert button: dismiss for now"))
            switch (alert.runModal(), r.installable) {
            case (.alertFirstButtonReturn, true): container.installUpdate(r)
            case (.alertFirstButtonReturn, false), (.alertSecondButtonReturn, true): NSWorkspace.shared.open(r.pageURL)
            default: break
            }
            return
        case .failed(let why):
            alert.messageText = why
            alert.informativeText = String(localized: "Try again later.")
        case .checking:
            // Another check (the one at launch) is still out: "up to date"
            // here could hide a release it is about to find.
            alert.messageText = String(localized: "Already checking for updates")
            alert.informativeText = String(localized: "Try again in a moment.")
        default:
            alert.messageText = String(localized: "Transcriberr is up to date")
            alert.informativeText = String(localized: "This is the latest version.")
        }
        alert.runModal()
    }

    /// Standard macOS About panel with author credits (macOS menu → About).
    @MainActor
    private static func showAbout() {
        let body: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.labelColor,
        ]
        let quiet: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        func link(_ title: String, _ url: String) -> NSAttributedString {
            NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .link: URL(string: url)!,
            ])
        }
        let credits = NSMutableAttributedString(
            string: String(localized: "Local-first transcription studio.\nParakeet · Whisper · local text models, on this Mac.\n"),
            attributes: body
        )

        // What's new in the running version, from the bundled notes.
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let notes = ReleaseNotes.bundled().map { ReleaseNotes.entries(for: version, in: $0) } ?? []
        if !notes.isEmpty {
            let left = NSMutableParagraphStyle()
            left.alignment = .left
            left.headIndent = 10
            left.paragraphSpacing = 3
            credits.append(NSAttributedString(string: String(localized: "\nWhat's new in \(version)\n"), attributes: [
                .font: NSFont.boldSystemFont(ofSize: 11),
                .foregroundColor: NSColor.labelColor,
            ]))
            for item in notes {
                credits.append(NSAttributedString(string: "•  \(item)\n", attributes: body.merging([.paragraphStyle: left]) { $1 }))
            }
            credits.append(link(String(localized: "All release notes"), "https://github.com/Ihnatov-yuri/Macos-Transcriber/releases"))
            credits.append(NSAttributedString(string: "\n", attributes: body))
        }

        credits.append(NSAttributedString(string: String(localized: "\nCreated by Yuri Ihnatov\n"), attributes: body))
        credits.append(link(String(localized: "How it was built"), "https://ihnatov.nl/transcriber/macos"))
        credits.append(NSAttributedString(string: "  ·  ", attributes: quiet))
        credits.append(link("ihnatov.nl", "https://ihnatov.nl"))
        credits.append(NSAttributedString(string: "  ·  ", attributes: quiet))
        credits.append(link("GitHub", "https://github.com/Ihnatov-yuri/Macos-Transcriber"))
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: credits,
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"):
                "© 2026 Yuri Ihnatov · PolyForm Noncommercial 1.0.0",
        ])
    }
}

/// Quit with a call on the Transcriberr Microphone: the call's mic goes
/// away with us (the device disappears and the call app picks another mic,
/// or none), so ask first.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var stoppingToQuit = false
    /// "Quit Anyway" was chosen while a stop hung: the next terminate goes.
    private var quitAnyway = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Read first: a modal alert below can change the current event.
        let deferred = Self.isSystemQuit(NSAppleEventManager.shared().currentAppleEvent)
        if quitAnyway { return .terminateNow }
        // A recording first: quitting would cut it short and skip what Stop
        // does for it.
        if stoppingToQuit {
            // The stop can hang (a device that never lets go): a second
            // Quit must still be able to end the app.
            return Self.askStillSaving() ? .terminateNow : .terminateCancel
        }
        if let model = AppContainer.shared?.activeRecordModel, model.holdsRecording {
            let alert = NSAlert()
            alert.messageText = String(localized: "A recording is in progress")
            alert.informativeText = String(localized: "Quitting now ends it. Stop and Quit saves it to the Library first.")
            alert.addButton(withTitle: String(localized: "Keep Recording"))
            alert.addButton(withTitle: String(localized: "Stop and Quit"))
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            stoppingToQuit = true
            // A logout, restart or shutdown (an Apple Event): answered later,
            // so macOS carries on once the recording is saved instead of
            // being called off. Measured: the main actor keeps running while
            // the answer is owed when the quit came from an event; from a
            // main-queue block (the app's own terminate calls) it would not,
            // so those, and ⌘Q, cancel here and quit again once saved.
            Task { @MainActor in
                let outcome = await Self.stopWatchingForHang(model)
                if outcome == .quitAnyway {
                    self.quitAnyway = true
                    if deferred { NSApp.reply(toApplicationShouldTerminate: true) } else { NSApp.terminate(nil) }
                    return
                }
                let saved = outcome == .saved
                self.stoppingToQuit = false
                if !saved {
                    // Said here too: the Record screen may have no window.
                    let failed = NSAlert()
                    failed.messageText = String(localized: "The recording could not be saved")
                    failed.informativeText = model.lastError ?? ""
                    failed.runModal()
                }
                if deferred {
                    NSApp.reply(toApplicationShouldTerminate: saved && Self.confirmQuitDuringCall())
                } else if saved {
                    NSApp.terminate(nil)
                }
            }
            return deferred ? .terminateLater : .terminateCancel
        }
        return Self.confirmQuitDuringCall() ? .terminateNow : .terminateCancel
    }

    /// A quit macOS sent (log out, restart, shut down, the Dock), which an
    /// answer of "cancel" would call off.
    static func isSystemQuit(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.eventID == AEEventID(kAEQuitApplication)
    }

    enum QuitStop: Equatable { case saved, failed, quitAnyway }

    /// The stop for a quit, with a way out when it takes too long. The
    /// question is put from the run loop, not from this task: an alert run
    /// from a main-actor task holds the main actor for as long as it is up,
    /// and the stop it asks about would stand still (measured). It goes
    /// away by itself once the stop is done.
    @MainActor
    private static func stopWatchingForHang(_ model: RecordModel) async -> QuitStop {
        var result: Bool?
        var anyway = false
        var asking: Task<Void, Never>?
        Task { @MainActor in result = await model.stopForQuit() }
        var waited = 0.0
        while result == nil, !anyway {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 0.1
            if waited >= 30, asking == nil {
                asking = Task { @MainActor in
                    if await askFromRunLoop(stillSaving: { result == nil }) { anyway = true }
                    asking = nil
                    waited = 0
                }
            }
        }
        if asking != nil { NSApp.abortModal() }
        if anyway { return .quitAnyway }
        return result == true ? .saved : .failed
    }

    @MainActor
    private static func askFromRunLoop(stillSaving: @escaping @MainActor () -> Bool) async -> Bool {
        await withCheckedContinuation { cont in
            RunLoop.main.perform(inModes: [.common]) {
                // Saved before the run loop got here: nothing to ask.
                MainActor.assumeIsolated { cont.resume(returning: stillSaving() ? askStillSaving() : false) }
            }
        }
    }

    /// True: quit anyway.
    @MainActor
    private static func askStillSaving() -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Still saving the recording")
        alert.informativeText = String(localized: "Transcriberr quits by itself once the recording is saved. Quitting now may lose its end.")
        alert.addButton(withTitle: String(localized: "Wait"))
        alert.addButton(withTitle: String(localized: "Quit Anyway"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Quit with a call on the Transcriberr Microphone: the call's mic goes
    /// away with us, so ask first. True: go ahead.
    @MainActor
    private static func confirmQuitDuringCall() -> Bool {
        guard VirtualMicrophone.shared.isInUseByCall else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "A call is using the Transcriberr Microphone")
        alert.informativeText = String(localized: "If you quit, the microphone disappears from the call. Most call apps then switch to your Mac's microphone without the echo filter; some go silent until you pick a microphone again.")
        alert.addButton(withTitle: String(localized: "Quit Anyway"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applicationWillTerminate(_ notification: Notification) {
        TranscriptionJobManager.noteCleanQuit()
        VirtualMicrophone.shared.shutdown()
    }
}

/// Settings lives in the main window: this also reopens a closed window, for
/// the menu bar item and the shortcut.
struct OpenSettingsItem: View {
    static let mainWindowID = "main"
    let container: AppContainer
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings\u{2026}") {
            NSApp.activate(ignoringOtherApps: true)
            container.requestSettingsPane()
            if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                openWindow(id: Self.mainWindowID)
            }
        }
    }
}

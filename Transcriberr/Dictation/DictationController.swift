import AppKit
import AVFoundation
import Foundation
import Observation
import Security
import SwiftData

/// Toggle-mode passes still queued or running, per dictation session.
nonisolated struct PendingPassCounter: Sendable, Equatable {
    private(set) var bySession: [Int: Int] = [:]

    var total: Int { bySession.values.reduce(0, +) }

    mutating func add(session: Int) { bySession[session, default: 0] += 1 }

    /// A pass ended. One of a cancelled session was already dropped.
    mutating func finish(session: Int) {
        guard let n = bySession[session] else { return }
        bySession[session] = n > 1 ? n - 1 : nil
    }

    /// The session was cancelled: its queued passes are dropped unrun.
    mutating func cancel(session: Int) { bySession[session] = nil }
}

/// Dictation state machine: hotkey → capture → recognize → clean → insert.
///
/// App-lifetime (owned by `AppContainer`) so a session started from the
/// menu bar or the global hotkey never depends on a view being alive. No
/// actor isolation on the type — every mutating method is `@MainActor`
/// individually (same `_SwiftData_SwiftUI` constraint as the other stores).
@Observable
nonisolated final class DictationController: @unchecked Sendable {

    enum Phase: Equatable {
        case idle
        case listening
        case transcribing
        case inserting
        /// Transient notice (no mic, nothing heard, copied-only…).
        case message(String)
    }

    /// Where the text goes.
    enum Target: Equatable {
        /// Paste into whatever app has keyboard focus.
        case frontmostApp
        /// Append to the in-app dictation pane.
        case pane
    }

    // MARK: - Observable state

    private(set) var phase: Phase = .idle
    /// Last recognized passage (HUD + pane footer).
    private(set) var lastText = ""
    /// Number of background passes still running in toggle mode.
    private(set) var pendingPasses = 0
    /// The same passes by session, so a cancel only drops its own.
    @ObservationIgnored private var pendingCounter = PendingPassCounter()
    /// In-app editor buffer.
    var paneText = ""
    private(set) var accessibilityTrusted = false
    /// Input Monitoring (kTCCServiceListenEvent). Keyboard event taps need
    /// it; on some macOS versions Accessibility alone is not enough, and the
    /// symptom is a silently deaf hotkey. Checked with the CG preflight call.
    private(set) var inputMonitoringGranted = false
    private(set) var hotkeyArmed = false
    /// What the monitor last saw ("flagsChanged keyCode=61 down"), so the
    /// Dictate screen can prove the key is being received.
    private(set) var lastHotkeyEvent = ""
    private(set) var hotkeyMechanism = ""
    /// Set by `DictationView` while it is on screen: a hotkey press with the
    /// app active then targets the pane instead of pasting into ourselves.
    /// While the pane is up and trust is missing, trust is re-checked every
    /// two seconds so the permission strip updates the moment the checkbox
    /// is ticked — no button press, no relaunch.
    var paneVisible = false {
        didSet { paneVisible ? startTrustWatch() : stopTrustWatch() }
    }
    private var trustWatch: Task<Void, Never>?
    private(set) var lastError: String?
    private(set) var sessionCount = 0
    /// Provisional text while still speaking (periodic decode of the buffer).
    private(set) var previewText = ""
    /// True once THIS session's first audio buffer has landed. Session-scoped
    /// on purpose: the capture's own flag stays true from the previous
    /// session until its (grace-delayed) stop runs, which is exactly the
    /// window in which a quick restart's bounce check and "OPENING MIC"
    /// label would read a stale value.
    private(set) var micOpen = false
    /// Capitalized words from the last passage that aren't in the vocabulary
    /// yet — offered as one-click additions.
    private(set) var suggestedNames: [String] = []
    private var previewLoop: Task<Void, Never>?
    private var previewInFlight = false

    /// What "scratch that" removes: the last passage we delivered.
    private struct LastInsertion {
        let target: Target
        let inserted: String      // exactly what went into the target app
        let paneLength: Int       // characters appended to the pane
        let app: String?          // bundle id of the app pasted into
        let at: Date
        var secret = false         // pasted into a password field
        var scratchable = true     // false for an edit: ⌘Z, not Backspace
    }
    private var lastInsertion: LastInsertion?
    /// Where the current session's text is going — captured at begin().
    private(set) var context = DictationContext()
    /// Formatting mode resolved from the per-app rules for this session.
    private(set) var activeMode: DictationSettings.FormatMode = .clean
    private var activeTone: DictationSettings.Tone = .neutral
    /// Style resolved for this session (off for passwords and verbatim apps).
    private(set) var activeStyle: DictationStyle = .off
    /// The style the text model is writing for a dictation session — for
    /// the footer and the HUD, and only while that session is the current
    /// one (an earlier session's rewrite must not label a newer session).
    /// A pad rewrite shows on the pad instead (`padRewriting`).
    var restyling: DictationStyle? { restylingSession == sessionID ? restylingStyle : nil }
    private var restylingStyle: DictationStyle?
    private var restylingSession: Int?
    /// A styled session's words, collected at every pause flush and
    /// rewritten once when the session ends.
    private struct StyledDraft {
        var chunks: [String] = []
        var samples: [Float] = []
        @MainActor var text: String { chunks.reduce("") { DictationText.join(existing: $0, new: $1) } }
    }
    private var styledDrafts: [Int: StyledDraft] = [:]
    /// The pad as it was before "Rewrite as…", for Undo.
    private(set) var padBeforeRewrite: String?
    /// The pad rewrite in progress, if any.
    private(set) var padRewriting: DictationStyle?
    /// The session the edit key started: an edit of selected text, not a
    /// dictation. Compared with `sessionID`, so a stale value is harmless.
    private(set) var editSession: Int?
    /// The current session edits a selection (HUD and menu wording).
    var isEditing: Bool { editSession != nil && editSession == sessionID }
    /// What the last dictation (or pasted edit) inserted, for Paste Last
    /// Dictation. In memory only, until the app quits, whatever the history
    /// setting; a password is never remembered.
    private(set) var lastDictation: String?
    @ObservationIgnored private var lastDictationSession: Int?
    @ObservationIgnored private var pastingLast = false

    let settings: DictationSettings
    let capture = UtteranceCapture()

    // MARK: - Dependencies

    private let factory: BackendFactory
    private let prompts: PromptStore
    private let repository: RecordingRepository
    private let uiPrefs: UIPrefs
    private let recorder: WavRecorder
    private let meetingRecorder: MeetingRecorder

    // MARK: - Internals

    private var monitor: HotkeyMonitor?
    /// The edit-by-voice key, when one is set.
    private var editMonitor: HotkeyMonitor?
    private var editPressedAt: Date?
    private var editHoldTimer: Task<Void, Never>?
    private var editCombo = false
    /// Why the edit key's press started nothing: said at the release of a
    /// plain long press.
    private var editRefusal: String?
    /// The dictation key went down during an edit hold: its release is not a tap.
    private var swallowHotkeyRelease = false
    /// The selection each edit session works on.
    private var editRequests: [Int: EditRequest] = [:]
    private var hud: DictationHUD?
    private var target: Target = .frontmostApp
    private var startTask: Task<Void, Never>?
    /// The stop of the previous session (finish or cancel). A new session
    /// awaits it before touching the capture, so a quick restart can never
    /// have its fresh engine torn down by the old session's stop.
    private var teardown: Task<Void, Never>?
    private var flushLoop: Task<Void, Never>?
    private var pipelineTail: Task<Void, Never>?
    private var messageTask: Task<Void, Never>?
    private var trustPoll: Task<Void, Never>?
    /// Sessions the user cancelled; their queued passes are dropped. Per
    /// session, not a global generation counter: cancelling the session being
    /// HELD (a too-short press, a modifier combo) would otherwise silently
    /// discard the previous session's passage that is still being recognized.
    private var cancelledSessions: Set<Int> = []
    /// Bumped by begin(): background loops belonging to an older session stop.
    private var sessionID = 0
    private var pressedAt: Date?
    private var comboUsed = false
    /// When the current session began (`begin()`); a stop tap in the first
    /// second, before any audio has landed, is a bounce, not a stop.
    private var sessionStartedAt = Date.distantPast
    /// Sessions whose words already reached the target through a pause
    /// flush. Their final pass may legitimately hold nothing but a silent
    /// tail — that must end like a success, not as "Nothing heard".
    private var deliveredSessions = Set<Int>()
    /// Something a session lost on the way (a passage not recognised, the
    /// microphone): said when it ends, in place of a clean success.
    private var sessionProblems: [Int: String] = [:]
    /// Sessions that queued at least one pause flush. A flush may still be
    /// in flight when the stop tap lands, so this — not `deliveredSessions`
    /// — decides whether a tiny final tail must still go through the queue
    /// (where it ends with the Tink once the flush has delivered).
    private var flushedSessions = Set<Int>()
    private static let stopBounceWindow: TimeInterval = 1.0
    private static let minimumSessionSeconds = 0.45   // ~0.3 s of speech room plus the tail grace
    private static let tailGraceNanoseconds: UInt64 = 150_000_000
    /// Hands-free: a session nobody has spoken into for this long was
    /// forgotten. It ends without a notice — everything said before was
    /// flushed at the pauses, so nothing is lost.
    private static let autoStopSilenceSeconds: TimeInterval = 60
    /// Toggle mode doubles as push-to-talk: a press held longer than this
    /// starts a session that ends on release (Wispr-style "tap or hold").
    private var holdTimer: Task<Void, Never>?
    private var holdSessionActive = false
    private static let holdThreshold: TimeInterval = 0.45
    /// Hold mode: the session the hotkey press itself started. A session
    /// begun from the menu, a URL or an App Intent is not held by the key,
    /// so a tap, a modifier combo or a re-arm must not throw it away.
    private var hotkeySession: Int?
    /// The session whose `capture.start()` succeeded. The capture of the
    /// previous session keeps running through its tail grace, and a new
    /// session's loops must not drain or snapshot that session's audio.
    private var captureSession: Int?
    private var activationObserver: NSObjectProtocol?
    private var appSwitchObserver: NSObjectProtocol?

    /// Passages recognized while another app was in front. They wait for
    /// their target app and paste when the user returns to it.
    /// Held text goes stale: after `heldPassageLifetime` the user has moved
    /// on (another chat, another document) and it stays in the pad only.
    private struct HeldPassage { let bundleId: String; let text: String; let at: Date }
    private var heldPassages: [HeldPassage] = []
    private static let heldPassageLifetime: TimeInterval = 10 * 60

    /// Held passages for `bundleId` that are still fresh, removed from the
    /// queue. Stale ones for any app are dropped on the way.
    @MainActor
    private func takeHeld(for bundleId: String) -> [HeldPassage] {
        let now = Date()
        heldPassages.removeAll { now.timeIntervalSince($0.at) > Self.heldPassageLifetime }
        let held = heldPassages.filter { $0.bundleId == bundleId }
        heldPassages.removeAll { $0.bundleId == bundleId }
        return held
    }

    init(
        settings: DictationSettings,
        factory: BackendFactory,
        prompts: PromptStore,
        repository: RecordingRepository,
        uiPrefs: UIPrefs,
        recorder: WavRecorder,
        meetingRecorder: MeetingRecorder
    ) {
        self.settings = settings
        self.factory = factory
        self.prompts = prompts
        self.repository = repository
        self.uiPrefs = uiPrefs
        self.recorder = recorder
        self.meetingRecorder = meetingRecorder
    }

    // MARK: - Bootstrap

    /// Called once the run loop is up: arms the hotkey (if trusted), re-checks
    /// trust every time the app comes to the front (the user returns from
    /// System Settings), and follows the hotkey preference live.
    @MainActor
    func bootstrap() {
        hud = DictationHUD(controller: self)
        capture.prewarm()
        armHotkey()
        refreshLearnedTerms()
        watchHotkeySetting()
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshTrust() }
        }
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let id = app?.bundleIdentifier else { return }
            Task { @MainActor [weak self] in self?.pasteHeld(for: id) }
        }
    }

    /// The user is back in an app that has dictation waiting: paste it.
    /// Settles briefly first so the focus lands in the field, and does
    /// nothing while a session is running (its delivery carries the held
    /// text in front of its own) or when the focus is a password field.
    @MainActor
    private func pasteHeld(for bundleId: String) {
        guard heldPassages.contains(where: { $0.bundleId == bundleId }) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleId,
                  !(NSApp.isActive && self.paneVisible) else { return }
            switch self.phase {
            case .listening, .transcribing, .inserting: return
            case .idle, .message: break
            }
            if DictationContext.capture(readText: false).isSecure {
                AppLog.info("dictation", "held passage not pasted — focus is a password field")
                return
            }
            let held = self.takeHeld(for: bundleId)
            guard !held.isEmpty else { return }
            let joined = held.map(\.text).reduce("") { DictationText.join(existing: $0, new: $1) }
            let preceding = self.settings.spacing == .auto ? FocusedTextContext.textBeforeCaret() : nil
            let payload = DictationText.forInsertion(joined, spacing: self.settings.spacing, preceding: preceding)
            AppLog.info("dictation", "pasting \(held.count) held passage(s) into \(bundleId)")
            if TextInserter.insert(payload, restoreClipboard: self.settings.restoreClipboard) == .pasted {
                // "Scratch that" can take it back like any other passage.
                self.lastInsertion = LastInsertion(target: .frontmostApp, inserted: payload, paneLength: 0,
                                                   app: bundleId, at: Date())
            }
        }
    }

    @MainActor
    private func watchHotkeySetting() {
        withObservationTracking {
            _ = settings.hotkey
            _ = settings.editHotkey
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.armHotkey()
                self.watchHotkeySetting()
            }
        }
    }

    @MainActor
    func refreshTrust() {
        let trusted = HotkeyMonitor.isTrusted()
        let listen = CGPreflightListenEventAccess()
        if trusted != accessibilityTrusted || listen != inputMonitoringGranted
            || (trusted && !hotkeyArmed && settings.hotkey != .off) {
            armHotkey()
        }
        accessibilityTrusted = trusted
        inputMonitoringGranted = listen
    }

    /// Shows the Input Monitoring prompt (adds the app to that list) and
    /// opens the pane so the user can tick it.
    @MainActor
    func requestInputMonitoring() {
        if !CGRequestListenEventAccess() {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                NSWorkspace.shared.open(url)
            }
        }
        trustPoll?.cancel()
        trustPoll = Task { @MainActor [weak self] in
            for _ in 0 ..< 60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if CGPreflightListenEventAccess() {
                    self.armHotkey()
                    return
                }
            }
        }
    }

    private func startTrustWatch() {
        trustWatch?.cancel()
        trustWatch = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.paneVisible {
                self.refreshTrust()
                if self.accessibilityTrusted && self.inputMonitoringGranted { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func stopTrustWatch() {
        trustWatch?.cancel()
        trustWatch = nil
    }

    /// System Settings → Privacy & Security → Accessibility.
    @MainActor
    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// True when this build's signature is ad-hoc: its identity is a per-build
    /// hash, so a permission ticked for an earlier build doesn't carry over.
    nonisolated static var isAdHocSigned: Bool {
        guard let code = try? secStaticCode() else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let flags = dict[kSecCodeInfoFlags as String] as? UInt32
        else { return false }
        return SecCodeSignatureFlags(rawValue: flags).contains(.adhoc)
    }

    private nonisolated static func secStaticCode() throws -> SecStaticCode {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code)
        guard status == errSecSuccess, let code else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return code
    }

    @MainActor
    func armHotkey() {
        // Re-arming mid-press must not strand a live session. Anything can
        // trigger this while the user is holding the key down — the HOTKEY
        // pill being cycled in settings, `refreshTrust` on app activation,
        // either permission poller — and `uninstall()` only resets the
        // MONITOR's state. The release would then never reach `handleHotkey`,
        // so the phase would stay `.listening` with the HUD up until the
        // 180-second watchdog fired and dumped the whole recording into the
        // target app.
        if isHeldByHotkey {
            AppLog.warn("dictation", "hotkey re-armed during a hold session — cancelling it")
            cancel(quiet: true)
        }
        hotkeySession = nil
        pressedAt = nil
        comboUsed = false
        holdSessionActive = false
        holdTimer?.cancel()
        holdTimer = nil
        monitor?.uninstall()
        monitor = nil
        editMonitor?.uninstall()
        editMonitor = nil
        editPressedAt = nil
        editCombo = false
        editRefusal = nil
        swallowHotkeyRelease = false
        editHoldTimer?.cancel()
        editHoldTimer = nil
        defer { armEditKey() }
        accessibilityTrusted = HotkeyMonitor.isTrusted()
        inputMonitoringGranted = CGPreflightListenEventAccess()
        AppLog.info("dictation", "permissions: accessibility=\(accessibilityTrusted) inputMonitoring=\(inputMonitoringGranted)")
        guard let code = settings.hotkey.keyCode else {
            hotkeyArmed = false
            return
        }
        guard accessibilityTrusted else {
            hotkeyArmed = false
            AppLog.info("dictation", "hotkey not armed — Accessibility not granted")
            return
        }
        let m = HotkeyMonitor(handler: { [weak self] event in
            Task { @MainActor [weak self] in self?.handleHotkey(event) }
        }, onTrace: { [weak self] trace in
            Task { @MainActor [weak self] in self?.lastHotkeyEvent = trace }
        })
        hotkeyArmed = m.install(keyCode: code)
        hotkeyMechanism = m.mechanism
        monitor = m
    }

    /// The second monitor, for the edit key. Its own event tap: a combo on
    /// one key must not cancel a session the other key holds.
    @MainActor
    private func armEditKey() {
        guard let code = settings.activeEditHotkey.keyCode, accessibilityTrusted else { return }
        let m = HotkeyMonitor(handler: { [weak self] event in
            Task { @MainActor [weak self] in self?.handleEditHotkey(event) }
        })
        if m.install(keyCode: code) { editMonitor = m }
    }

    /// Shows the system Accessibility prompt, then polls for a minute so the
    /// hotkey arms itself the moment the checkbox is ticked.
    @MainActor
    func requestAccessibility() {
        _ = HotkeyMonitor.isTrusted(prompt: true)
        trustPoll?.cancel()
        trustPoll = Task { @MainActor [weak self] in
            for _ in 0 ..< 60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if HotkeyMonitor.isTrusted() {
                    self.armHotkey()
                    return
                }
            }
        }
    }

    // MARK: - Hotkey handling

    @MainActor
    private func handleHotkey(_ event: HotkeyMonitor.Event) {
        AppLog.info("dictation", "hotkey \(event) · mode=\(settings.mode.rawValue) phase=\(phase)")
        // The edit key holds this session and its release ends it: the
        // dictation key must not cut the instruction short. Its release is
        // swallowed too, also when it comes after the edit ended: in toggle
        // mode it would read as a tap and start a dictation.
        if phase == .listening, editSession == sessionID, event != .otherKeyDown {
            // A press, or the release of a press made just before the edit
            // key (its hold timer still pending): neither is a tap.
            Self.gateHotkey(event, duringEdit: true, swallow: &swallowHotkeyRelease)
            pressedAt = nil
            comboUsed = true
            holdTimer?.cancel()
            return
        }
        if Self.gateHotkey(event, duringEdit: false, swallow: &swallowHotkeyRelease) {
            pressedAt = nil
            holdTimer?.cancel()
            return
        }
        switch event {
        case .pressed:
            pressedAt = Date()
            comboUsed = false
            holdSessionActive = false
            holdTimer?.cancel()
            switch settings.mode {
            case .hold:
                if canBegin {
                    begin(target: resolveTarget())
                    if phase == .listening { hotkeySession = sessionID }
                }
            case .toggle:
                // Still held after the threshold and nothing else pressed →
                // push-to-talk session (ends on release). A quick tap toggles.
                let target = resolveTarget()
                holdTimer = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(Self.holdThreshold * 1_000_000_000))
                    guard let self, !Task.isCancelled, self.pressedAt != nil, !self.comboUsed,
                          self.phase != .listening, self.canBegin else { return }
                    self.holdSessionActive = true
                    self.begin(target: target)
                }
            }
        case .otherKeyDown:
            comboUsed = true
            holdTimer?.cancel()
            // ⌥-e, ⌘-c … while the key is held: the user wanted the modifier.
            if isHeldByHotkey {
                holdSessionActive = false
                cancel(quiet: true)
            }
        case .released:
            let held = pressedAt.map { Date().timeIntervalSince($0) } ?? 0
            pressedAt = nil
            holdTimer?.cancel()
            switch settings.mode {
            case .hold:
                guard phase == .listening else { return }
                guard hotkeySession == sessionID else {
                    // Started from the menu, a URL or an intent: the key
                    // acts like a toggle tap and ends it.
                    if !comboUsed { toggle(target: resolveTarget()) }
                    return
                }
                if held < 0.25 { cancel(quiet: true) } else { finish() }
            case .toggle:
                if holdSessionActive {
                    holdSessionActive = false
                    if phase == .listening { finish() }
                    return
                }
                guard !comboUsed, held < 0.8 else { return }
                toggle(target: resolveTarget())
            }
        }
    }

    /// A listening session that ends when the hotkey is released.
    private var isHeldByHotkey: Bool {
        guard phase == .listening else { return false }
        return holdSessionActive || (settings.mode == .hold && hotkeySession == sessionID)
            || editSession == sessionID
    }

    private func isMessage(_ p: Phase) -> Bool {
        if case .message = p { return true }
        return false
    }

    @MainActor
    private func resolveTarget() -> Target {
        (NSApp.isActive && paneVisible) ? .pane : .frontmostApp
    }

    // MARK: - Session control

    @MainActor
    func toggle(target: Target) {
        switch phase {
        case .listening:
            // A second tap before the mic has delivered anything is a
            // bounce (seen in the log: tap, tap 0.28 s later, zero frames),
            // not a stop. Bounded to the first second so a mic that never
            // delivers can still be stopped.
            let age = Date().timeIntervalSince(sessionStartedAt)
            if !micOpen, age < Self.stopBounceWindow {
                AppLog.info("dictation", String(format: "stop tap ignored — no audio yet, %.0f ms after start", age * 1000))
                return
            }
            finish()
        case .idle, .message, .transcribing, .inserting: begin(target: target)
        }
    }

    /// A new session may start while the previous passage is still being
    /// recognized (the engine is free — capture stopped at finish); only an
    /// active capture blocks.
    private var canBegin: Bool {
        switch phase {
        case .listening: return false
        default:         return true
        }
    }

    /// Menu / keyboard shortcut entry point.
    @MainActor
    func toggleFromMenu() {
        toggle(target: resolveTarget())
    }

    /// Set by AppContainer: switches the window to the Dictate screen.
    var onShowPane: (() -> Void)?

    /// `transcriberr://dictate/<start|stop|toggle|cancel|pane>` for Raycast,
    /// Stream Deck, scripts… (`transcriberr://dictate` alone toggles). A
    /// session a link starts always writes to the Dictate screen, also under
    /// `open -g`: any app or web page can open the link, and pasting into the
    /// front app would let one without microphone access bring itself forward
    /// and receive what the room said. The hotkey, the menu and the Shortcuts
    /// actions still paste into the front app. Settings → Dictation can turn
    /// the links off.
    @MainActor
    func handle(url: URL) {
        guard url.scheme?.lowercased() == "transcriberr" else { return }
        let host = url.host?.lowercased() ?? ""
        let action = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard host == "dictate" else { return }
        guard settings.urlActions else {
            AppLog.info("dictation", "url action ignored: links are off in Settings")
            return
        }
        AppLog.info("dictation", "url action: \(action.isEmpty ? "toggle" : action)")
        // A link only ends a session a link started: a web page opening
        // /stop or /cancel must not cut off what the user is dictating with
        // the hotkey.
        let linkOwnsSession = linkSessionID == sessionID
        switch action {
        case "start", "begin":
            beginFromLink()
        case "stop", "finish":
            if linkOwnsSession { finish() } else { AppLog.info("dictation", "url stop ignored: not a link's session") }
        case "cancel":
            if linkOwnsSession { cancel() } else { AppLog.info("dictation", "url cancel ignored: not a link's session") }
        case "pane", "show":
            NSApp.activate(ignoringOtherApps: true)
            onShowPane?()
        default:
            if canBegin { beginFromLink() }
            else if linkOwnsSession { toggle(target: .pane) }
            else { AppLog.info("dictation", "url toggle ignored: not a link's session") }
        }
    }

    /// The session a `transcriberr://dictate` link started, if any.
    private var linkSessionID: Int?

    @MainActor
    private func beginFromLink() {
        guard canBegin else { return }
        let before = sessionID
        begin(target: .pane)
        if sessionID != before { linkSessionID = sessionID }
    }

    @MainActor
    func begin(target: Target, edit: Bool = false) {
        guard canBegin else { return }
        lastError = nil
        // `isCapturing` covers a recorder that is still starting (seconds of
        // voice-processing setup), when its state has not turned yet: a
        // second engine on the same input device must not open then.
        if recorder.isCapturing {
            showMessage(String(localized: "Stop the recording first")); return
        }
        if case .recording = recorder.state {
            showMessage(String(localized: "Stop the recording first")); return
        }
        if case .paused = recorder.state {
            showMessage(String(localized: "Stop the recording first")); return
        }
        if meetingRecorder.isCapturing {
            showMessage(String(localized: "Stop the meeting recording first")); return
        }
        messageTask?.cancel()
        self.target = target
        sessionID &+= 1
        let session = sessionID
        if edit { editSession = session }
        // Snapshot the destination NOW: the app in front at the key press is
        // the one that gets the text, and its field decides the register.
        if target == .frontmostApp {
            context = DictationContext.capture(readText: settings.readContext && !edit)
        } else {
            context = DictationContext()
            context.appName = "Transcriberr"
            context.bundleId = Bundle.main.bundleIdentifier
        }
        let rule = settings.rule(for: context.bundleId)
        activeMode = context.isSecure ? .verbatim : (rule?.mode ?? settings.defaultMode)
        if let tone = rule?.tone, tone != .auto { activeTone = tone } else { activeTone = context.inferredTone }
        activeStyle = Self.resolveStyle(settings.style, mode: activeMode, context: context)
        if edit {
            // The words are an instruction: no formatting, no style.
            activeMode = .verbatim
            activeStyle = .off
        }
        AppLog.info("dictation", "target \(context.appName ?? "?") [\(context.bundleId ?? "-")] role=\(context.role ?? "-") mode=\(activeMode.rawValue) tone=\(activeTone.rawValue) style=\(activeStyle.rawValue) context=\(context.preceding?.count ?? 0)ch")
        phase = .listening
        lastText = ""
        sessionStartedAt = Date()
        micOpen = false
        updateHUD()
        // The ready cue plays when the first buffer lands, not now: the
        // engine takes 30–300 ms to open (more on Bluetooth), and a Pop
        // before that invites the user to speak into a closed mic, losing
        // the first word of a short utterance.
        capture.onAudioArrived = { [weak self] in
            guard let self, self.sessionID == session, self.phase == .listening else { return }
            self.micOpen = true
            self.playSound("Pop")
        }

        // Warm the engine while the user is still talking.
        let backend = factory.backend(for: settings.engine)
        Task {
            if await !backend.isReady { try? await backend.load(modelPath: nil) }
        }

        capture.onCaptureLost = { [weak self] in
            guard let self, self.sessionID == session, self.phase == .listening else { return }
            self.sessionProblems[session] = String(localized: "The microphone was lost, so the dictation ended there")
            self.finish()
        }

        let previousTeardown = teardown
        startTask = Task { @MainActor [weak self] in
            await previousTeardown?.value
            guard let self, self.sessionID == session, self.phase == .listening else { return }
            do {
                self.capture.voiceProcessing = self.settings.voiceProcessing
                try await self.capture.start()
                self.captureSession = session
            } catch {
                AppLog.error("dictation", "capture failed: \(error.localizedDescription)")
                // start() can suspend (first mic prompt, Bluetooth); a newer
                // session may be listening by now and must keep its phase.
                guard self.sessionID == session, self.phase == .listening else { return }
                self.lastError = error.localizedDescription
                self.editRequests[session] = nil
                self.flushLoop?.cancel()
                self.showMessage(error.localizedDescription)
            }
        }

        // An edit is one instruction, held: never cut at a pause.
        if settings.mode == .toggle && !edit { startFlushLoop() }
        else { startHoldWatchdog() }
        previewText = ""
        if settings.livePreview { startPreviewLoop() }
    }

    /// Live preview: every 2.5 s decode everything buffered since the last
    /// flush and show it as provisional text. Parakeet is ~100× realtime, so
    /// even a 60 s buffer costs a fraction of a second; a final pass in
    /// flight always takes precedence (one engine, strictly serialized).
    @MainActor
    private func startPreviewLoop() {
        previewLoop?.cancel()
        let session = sessionID
        previewLoop = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, session == self.sessionID, self.phase == .listening {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard session == self.sessionID, self.phase == .listening, self.capture.isRunning,
                      self.captureSession == session, self.capture.hasVoiceSinceDrain,
                      !self.previewInFlight, self.pendingPasses == 0,
                      !self.context.isSecure   // never show a password on screen
                else { continue }
                let samples = self.capture.snapshot()
                guard samples.count >= 16_000 else { continue }
                self.previewInFlight = true
                defer { self.previewInFlight = false }
                let backend = self.factory.backend(for: self.settings.engine)
                guard await backend.isReady else { continue }
                let gained = UtteranceCapture.applyGain(samples, sensitivity: RecorderSettings.micSensitivityNow)
                let languages = self.settings.languages
                if let text = try? await backend.transcribeChunk(
                    samples: gained, languages: languages, translateTo: nil, diarize: false,
                    previousContext: nil, speakerHints: []), session == self.sessionID, self.phase == .listening {
                    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { self.previewText = cleaned }
                }
            }
        }
    }

    /// Release / second tap: stop capturing and process the last passage.
    @MainActor
    func finish() {
        guard phase == .listening else { return }
        flushLoop?.cancel()
        flushLoop = nil
        previewLoop?.cancel()
        previewLoop = nil
        phase = .transcribing
        updateHUD()
        let start = startTask
        let session = sessionID
        // Frozen NOW: `begin()` may overwrite target/context/mode/tone during
        // the awaits below (release-then-press inside the tail grace).
        let passage = currentPassage(session: session)
        teardown = Task { @MainActor [weak self] in
            await start?.value
            // Tail grace: the key goes down while the last syllable is still
            // in the HAL's buffer. Let it land before the engine stops.
            try? await Task.sleep(nanoseconds: Self.tailGraceNanoseconds)
            guard let self else { return }
            let samples = self.capture.stop()
            // Only a cancel drops the audio. A new session may already be
            // listening by now (fast double tap) — the passage still counts.
            guard !self.cancelledSessions.contains(session) else { return }
            let seconds = Double(samples.count) / UtteranceCapture.sampleRate
            if seconds < Self.minimumSessionSeconds, !self.flushedSessions.contains(session) {
                // Too short to hold a word and nothing delivered earlier:
                // back to idle without a notice.
                AppLog.info("dictation", String(format: "session ended with %.2fs of audio — dropped quietly", seconds))
                self.editRequests[session] = nil
                // .inserting too: an earlier session's passage may have
                // landed meanwhile, and nothing else would end that phase.
                if let problem = self.sessionProblems.removeValue(forKey: session) {
                    self.finalMessage(problem, session: session)
                } else if self.phase == .transcribing || self.phase == .inserting {
                    self.phase = .idle
                    self.updateHUD()
                }
                return
            }
            self.enqueue(samples, final: true, passage: passage)
        }
    }

    /// End a listening session with nothing to recognize: capture stops,
    /// nothing is queued, no notice. Unlike `cancel()` the session is
    /// not marked cancelled, so passes already flushed still land.
    @MainActor
    private func endQuietly(_ reason: String) {
        guard phase == .listening else { return }
        AppLog.info("dictation", reason)
        // A styled session has delivered nothing yet: its flushed words wait
        // for the final pass, which writes and inserts them all.
        if activeStyle != .off, flushedSessions.contains(sessionID) || styledDrafts[sessionID] != nil {
            finish()
            return
        }
        flushLoop?.cancel()
        flushLoop = nil
        previewLoop?.cancel()
        previewLoop = nil
        previewText = ""
        let start = startTask
        teardown = Task { @MainActor [weak self] in
            await start?.value
            self?.capture.stop()
        }
        phase = .idle
        updateHUD()
    }

    @MainActor
    func cancel(quiet: Bool = false) {
        let keepDraft = Self.keepsStyledDraftOnCancel(
            quiet: quiet, style: activeStyle,
            hasDraft: styledDrafts[sessionID] != nil || flushedSessions.contains(sessionID))
        if keepDraft {
            // A quiet cancel is a key combo while the hotkey is held, not the
            // user throwing the dictation away. Unstyled, the words said
            // before it were already pasted at the pauses; a styled session
            // still holds them, so they are written and delivered (the
            // unflushed tail is dropped, as before). An empty final pass
            // queues behind the flushes still in flight.
            AppLog.info("dictation", "quiet cancel of a styled session — delivering what was collected")
            enqueue([], final: true, passage: currentPassage(session: sessionID))
        } else {
            cancelledSessions.insert(sessionID)
            styledDrafts[sessionID] = nil
            editRequests[sessionID] = nil
        }
        flushLoop?.cancel()
        flushLoop = nil
        previewLoop?.cancel()
        previewLoop = nil
        previewText = ""
        let start = startTask
        teardown = Task { @MainActor [weak self] in
            await start?.value
            self?.capture.stop()
        }
        // Only this session's queued passes: an earlier session's passage
        // still being recognized keeps "writing…" until it lands (a reset
        // to 0 would hide it, and its own decrements would then be clamped
        // away).
        if !keepDraft {
            pendingCounter.cancel(session: sessionID)
            pendingPasses = pendingCounter.total
        }
        if quiet {
            phase = .idle
            updateHUD()
        } else {
            showMessage(String(localized: "Cancelled", comment: "Dictation HUD: the dictation was cancelled"))
        }
    }

    /// Toggle mode: flush a passage whenever speech is followed by a pause,
    /// so long hands-free dictation lands paragraph by paragraph and a
    /// 10-minute session never becomes one giant chunk.
    @MainActor
    private func startFlushLoop() {
        flushLoop?.cancel()
        let session = sessionID
        flushLoop = Task { @MainActor [weak self] in
            var lastVoiceAt = Date()
            while let self, !Task.isCancelled, session == self.sessionID, self.phase == .listening {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard self.capture.isRunning, self.captureSession == session else { continue }
                if self.capture.hasVoiceSinceDrain { lastVoiceAt = Date() }
                let quietFor = Date().timeIntervalSince(lastVoiceAt)
                if quietFor >= Self.autoStopSilenceSeconds {
                    self.endQuietly(String(format: "no speech for %.0f s — ending the hands-free session", quietFor))
                    return
                }
                let silence = self.capture.silenceSeconds
                let buffered = self.capture.bufferedSeconds
                let flushOnPause = self.capture.hasVoiceSinceDrain && silence >= self.settings.pauseFlushSeconds
                // Hard cap: a passage longer than a minute is cut at the next
                // short gap, or at 90 s regardless.
                let flushOnLength = self.capture.hasVoiceSinceDrain
                    && ((buffered >= 60 && silence >= 0.4) || buffered >= 90)
                if flushOnPause || flushOnLength {
                    let samples = self.capture.drain()
                    self.enqueue(samples, final: false, passage: self.currentPassage(session: session))
                }
                if !self.capture.hasVoiceSinceDrain, buffered > 20 {
                    // Nothing but room tone: drop it so silence never
                    // accumulates into a bogus 90 s "utterance".
                    _ = self.capture.drain()
                }
            }
        }
    }

    /// Hold mode safety: a stuck key must not record forever.
    @MainActor
    private func startHoldWatchdog() {
        flushLoop?.cancel()
        let session = sessionID
        flushLoop = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, session == self.sessionID, self.phase == .listening {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if self.captureSession == session, self.capture.elapsedSeconds >= 180 {
                    AppLog.warn("dictation", "hold session hit 180 s — finishing")
                    self.finish()
                    return
                }
            }
        }
    }

    // MARK: - Pipeline

    /// Everything about the session a passage belongs to, frozen when the
    /// passage is queued.
    ///
    /// `target`, `context`, `activeMode` and `activeTone` are session-global
    /// and `begin()` overwrites all four the instant a new session starts —
    /// but a passage deliberately OUTLIVES its session (`canBegin` allows a
    /// new one while the previous passage is still being recognized, which
    /// is the normal tap-stop-tap-start rhythm). Reading them from `self`
    /// later would format a passage dictated into Slack with the next
    /// session's mode and tone, prompt it with the next session's surrounding
    /// text, and deliver it to the next session's target: the scratch pad,
    /// or whatever app the second session was aimed at.
    private struct Passage {
        let target: Target
        let context: DictationContext
        let mode: DictationSettings.FormatMode
        let tone: DictationSettings.Tone
        let style: DictationStyle
        let session: Int
        /// An edit of selected text: the words are the instruction.
        let isEdit: Bool
    }

    /// Passes run strictly in order (one shared engine, and the text must
    /// arrive in the order it was spoken).
    @MainActor
    private func currentPassage(session: Int) -> Passage {
        Passage(target: target, context: context, mode: activeMode, tone: activeTone, style: activeStyle,
                session: session, isEdit: editSession == session)
    }

    @MainActor
    private func enqueue(_ samples: [Float], final: Bool, passage: Passage) {
        let session = passage.session
        let prior = pipelineTail
        if final {
            flushedSessions.remove(session)
        } else {
            pendingCounter.add(session: session)
            pendingPasses = pendingCounter.total
            flushedSessions.insert(session)
        }
        pipelineTail = Task { @MainActor [weak self] in
            await prior?.value
            guard let self else { return }
            defer {
                if !final {
                    self.pendingCounter.finish(session: session)
                    self.pendingPasses = self.pendingCounter.total
                }
            }
            guard !self.cancelledSessions.contains(session) else { return }
            await self.processUtterance(samples, final: final, passage: passage)
        }
    }

    @MainActor
    private func processUtterance(_ raw: [Float], final: Bool, passage: Passage) async {
        let seconds = Double(raw.count) / UtteranceCapture.sampleRate
        let samples = UtteranceCapture.applyGain(raw, sensitivity: RecorderSettings.micSensitivityNow)

        // Empty / silent passes end quietly.
        guard samples.count >= 8_000, Self.hasSpeech(samples) else {
            AppLog.info("dictation", String(format: "skip %.2fs — no speech", seconds))
            if final {
                // A styled session's last pass may be a silent tail after
                // words collected at the pauses: those still get written.
                if passage.style != .off, let draft = styledDrafts.removeValue(forKey: passage.session),
                   !draft.chunks.isEmpty {
                    await deliverStyled(draft, passage: passage)
                } else {
                    endEmptyFinal(passage: passage)
                }
            }
            return
        }

        // A password is never sent to a cloud engine. The other
        // safeguards (verbatim mode, no polish, no history, no pane) keep it
        // on this Mac, but not the recognition itself: with OpenAI or
        // Gemini as the dictation engine it would upload the spoken password.
        if Self.mustRefuseSecure(passage.context, engine: settings.engine) {
            AppLog.warn("dictation", "password field with a cloud engine — passage dropped, nothing sent")
            if final {
                deliveredSessions.remove(passage.session)
                finalMessage(String(localized: "Passwords are dictated with a local engine only"), session: passage.session)
            }
            return
        }
        let backend = factory.backend(for: settings.engine)
        let text: String
        do {
            if await !backend.isReady {
                try await Self.withTimeout(seconds: 240) { try await backend.load(modelPath: nil) }
            }
            let t0 = Date()
            // Language: the explicit setting, else the language of the text
            // already in the field (a Dutch email keeps getting Dutch).
            var languages = settings.languages
            if languages.isEmpty, settings.languageFromContext, let lang = passage.context.contextLanguage {
                languages = [lang]
            }
            let spoken = languages
            let recognized = try await Self.withTimeout(seconds: 60) {
                try await backend.transcribeChunk(
                    samples: samples,
                    languages: spoken,
                    translateTo: nil,
                    diarize: false,
                    previousContext: nil,
                    speakerHints: []
                )
            }
            AppLog.info("dictation", String(
                format: "recognized %.1fs → %d chars in %.2fs", seconds, recognized.count,
                Date().timeIntervalSince(t0)))
            if passage.isEdit {
                // Out of the pipeline: the next dictation does not wait for
                // the text model.
                Task { @MainActor [weak self] in await self?.applyEdit(instruction: recognized, passage: passage) }
                return
            }
            // A session cancelled during recognition must not act either —
            // "scratch that" would still Backspace the previous passage away.
            if settings.spokenCommands, passage.mode != .verbatim, DictationText.isScratchOnly(recognized),
               !cancelledSessions.contains(passage.session) {
                // In a styled session nothing has been inserted yet: "scratch
                // that" drops the last collected piece instead.
                if passage.style != .off {
                    var draft = styledDrafts.removeValue(forKey: passage.session) ?? StyledDraft()
                    if !draft.chunks.isEmpty { draft.chunks.removeLast() }
                    AppLog.info("dictation", "scratch that → dropped the last collected piece of a styled session")
                    if !final {
                        styledDrafts[passage.session] = draft
                        lastText = draft.text
                    } else if !draft.chunks.isEmpty {
                        await deliverStyled(draft, passage: passage)
                    } else {
                        finalMessage(String(localized: "Removed the last passage"), session: passage.session)
                    }
                    return
                }
                if !final { deliveredSessions.insert(passage.session) }
                await scratchLastInsertion(final: final, passage: passage)
                return
            }
            var cleaned: String
            switch passage.mode {
            case .verbatim:
                // Terminals, editors, search boxes: nothing clever, and no
                // spoken commands (a "new line" in a terminal would execute).
                cleaned = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
            case .clean, .smart:
                cleaned = DictationText.process(recognized, options: DictationText.Options(
                    destutter: settings.destutter,
                    commands: settings.spokenCommands,
                    selfCorrections: settings.selfCorrections,
                    vocabulary: settings.applyVocabulary ? vocabularyTerms() : []
                ))
                // A styled session is rewritten whole at the end; polishing
                // each piece first would only cost time.
                if passage.mode == .smart, passage.style == .off, !cleaned.isEmpty {
                    cleaned = await polish(cleaned, passage: passage)
                }
            }
            text = cleaned
        } catch {
            AppLog.error("dictation", "recognition failed: \(error.localizedDescription)")
            editRequests[passage.session] = nil
            lastError = error.localizedDescription
            // Recognition failing must not throw the speech away: with
            // history on, the audio is kept and can be transcribed again.
            if settings.keepHistory, !passage.context.isSecure, !passage.isEdit,
               !cancelledSessions.contains(passage.session) {
                saveHistory(samples: raw, seconds: seconds,
                            text: String(localized: "[Not recognised: transcribe this recording again]"))
            }
            if !final {
                sessionProblems[passage.session] = String(localized: "Part of this dictation was not recognised")
            }
            if final {
                let earlier = sessionProblems.removeValue(forKey: passage.session)
                // The words collected before the failing pass are still written.
                if passage.style != .off, let draft = styledDrafts.removeValue(forKey: passage.session),
                   !draft.chunks.isEmpty, !cancelledSessions.contains(passage.session) {
                    sessionProblems[passage.session] = earlier
                        ?? String(localized: "Part of this dictation was not recognised")
                    await deliverStyled(draft, passage: passage)
                } else {
                    finalMessage(String(localized: "Recognition failed: \(error.localizedDescription)"), session: passage.session)
                }
            }
            return
        }
        guard !cancelledSessions.contains(passage.session) else {
            styledDrafts[passage.session] = nil
            return
        }

        // Styled: collect at every pause, write once at the end.
        if passage.style != .off {
            var draft = styledDrafts.removeValue(forKey: passage.session) ?? StyledDraft()
            if !text.isEmpty { draft.chunks.append(text) }
            draft.samples += raw
            guard final else {
                styledDrafts[passage.session] = draft
                lastText = draft.text
                AppLog.info("dictation", "styled session: collected \(draft.chunks.count) piece(s), \(draft.text.count) chars")
                return
            }
            if draft.chunks.isEmpty {
                endEmptyFinal(passage: passage)
            } else {
                await deliverStyled(draft, passage: passage)
            }
            return
        }

        guard !text.isEmpty else {
            if final { endEmptyFinal(passage: passage) }
            return
        }
        land(text, raw: raw, final: final, passage: passage)
    }

    /// The end of every pass that has text: show it, deliver it, keep it in
    /// the history, and close the session with the right notice. `notice`
    /// replaces the quiet success ending (a styled rewrite that fell back
    /// to the spoken words says so).
    @MainActor
    private func land(_ text: String, raw: [Float], final: Bool, passage: Passage, notice: String? = nil) {
        let seconds = Double(raw.count) / UtteranceCapture.sampleRate

        // A password-field passage is pasted and nothing else. Switching the
        // mode to verbatim alone would still send it everywhere a normal one
        // goes: the HUD, name suggestions, and with history on a Recording
        // row, the JSON backups and the knowledge base served over MCP.
        let secret = passage.context.isSecure
        lastText = secret ? String(repeating: "•", count: min(text.count, 12)) : text
        previewText = ""
        sessionCount += 1
        let outcome = deliver(text, passage: passage)
        if final { deliveredSessions.remove(passage.session) } else { deliveredSessions.insert(passage.session) }
        if !secret {
            suggestNames(from: text)
            rememberLast(text, session: passage.session)
        }

        if settings.keepHistory, !secret {
            saveHistory(samples: raw, seconds: seconds, text: text)
        }

        // An earlier pass of this session was lost: say so at the end
        // instead of ending as a clean success.
        let problem = final ? sessionProblems.removeValue(forKey: passage.session) : nil
        let notice = notice ?? problem

        if final {
            playSound("Tink")
            // A new session may already be listening, or recognizing its own
            // final pass while this one was being rewritten — never clobber
            // its phase or its notices.
            let stillOurs = Self.ownsPhase(passageSession: passage.session, currentSession: sessionID, phase: phase)
            guard stillOurs else {
                AppLog.info("dictation", "passage of an earlier session landed (\(outcome)); the newer session keeps the screen")
                return
            }
            switch outcome {
            case .pasted, .paneAppended:
                if let notice {
                    finalMessage(notice, session: passage.session)
                } else {
                    phase = .idle
                    updateHUD(showResultBriefly: true)
                }
            case .copiedOnly:
                finalMessage(String(localized: "Copied — press ⌘V. Grant Accessibility to auto-insert."), session: passage.session)
            case .appChanged:
                finalMessage(secret ? String(localized: "You switched apps — password not inserted")
                                    : String(localized: "You switched apps — pastes when you return"), session: passage.session)
            case .fieldChanged:
                finalMessage(secret ? String(localized: "You left the password field — password not inserted")
                                    : String(localized: "Password field — the text is in the Dictate pad"), session: passage.session)
            }
        } else if outcome == .copiedOnly {
            // Keep listening, but tell the user once.
            AppLog.warn("dictation", "toggle flush copied only (no Accessibility)")
        }
    }

    private enum DeliveryOutcome: Equatable { case pasted, paneAppended, copiedOnly, appChanged, fieldChanged }

    @MainActor
    private func deliver(_ text: String, passage: Passage) -> DeliveryOutcome {
        // The user may have come back to the pane mid-session; never paste
        // into our own window when the pane is what's showing.
        // A password never lands in the pad (on screen, copyable, savable to
        // the library): a secret passage whose field is gone is dropped.
        let secret = passage.context.isSecure
        let usePane = passage.target == .pane || (NSApp.isActive && paneVisible && !secret)
        if usePane {
            let before = paneText.count
            paneText = DictationText.join(existing: paneText, new: text)
            lastInsertion = LastInsertion(target: .pane, inserted: text,
                                          paneLength: paneText.count - before, app: nil, at: Date(),
                                          secret: passage.context.isSecure)
            return .paneAppended
        }
        if passage.session == sessionID, phase == .transcribing {
            phase = .inserting
            updateHUD()
        }
        // The app that was in front when the hotkey went down is the app
        // that gets the text, so check it is still in front. Recognition
        // takes anywhere from a moment to the 45 s polish timeout, and a
        // ⌘-Tab in between would send the ⌘V somewhere else entirely: a
        // terminal (where a spoken "new paragraph" then EXECUTES the line),
        // a password field, somebody else's chat window. The secure-field and
        // mode decisions were all made for the original app, so a passage
        // cleared for a normal field could land in a secure one.
        var text = text
        if let expected = passage.context.bundleId,
           let current = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
            if current != expected {
                // Hold the passage for the target app and paste it when the
                // user comes back, in spoken order. A password is never held.
                AppLog.warn("dictation", "target app changed (\(expected) → \(current)) — holding passage for the target")
                if !secret {
                    paneText = DictationText.join(existing: paneText, new: text)
                    heldPassages.append(HeldPassage(bundleId: expected, text: text, at: Date()))
                }
                lastInsertion = nil
                return .appChanged
            }
            // Same app, but the focus may have moved between a password
            // field and a normal one since the session began. Only a read
            // that reached the field (it has a role) decides.
            let focus = DictationContext.capture(readText: false)
            if focus.role != nil, focus.isSecure != secret {
                if secret {
                    // A password must not land as visible text: dropped.
                    AppLog.warn("dictation", "left the password field before delivery — passage dropped")
                } else {
                    // Prose must not be typed into a password field: the
                    // pad keeps it.
                    AppLog.warn("dictation", "focus moved to a password field — passage kept in the pad")
                    paneText = DictationText.join(existing: paneText, new: text)
                }
                lastInsertion = nil
                return .fieldChanged
            }
            // Back in the target app: earlier held passages go first, never
            // in front of a password (they would be pasted into its field).
            let held = secret ? [] : takeHeld(for: expected)
            if !held.isEmpty {
                text = (held.map(\.text) + [text]).reduce("") { DictationText.join(existing: $0, new: $1) }
            }
        }
        // Context-aware join: look at what's left of the caret when the
        // target app exposes it through Accessibility. Never for a password:
        // the spacing rule would append a space (or capitalize the first
        // letter), so the dictated password would not match. And it is
        // never left on the clipboard for the next ⌘V anywhere.
        // A passage right behind the previous one (a toggle-mode pause
        // flush, then the stop) would read the field before the previous ⌘V
        // has landed, and be spaced and capitalized against the text from
        // BEFORE that passage: "…first passage.Second passage". What will
        // sit left of the caret by then is the passage still in flight.
        let preceding: String?
        if settings.spacing == .auto && !secret {
            if TextInserter.isPasteInFlight, let last = lastInsertion, last.target == .frontmostApp, !last.secret,
               last.app != nil, last.app == NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
                preceding = last.inserted
            } else {
                preceding = FocusedTextContext.textBeforeCaret()
            }
        } else {
            preceding = nil
        }
        let payload = secret ? text : DictationText.forInsertion(text, spacing: settings.spacing, preceding: preceding)
        switch TextInserter.insert(payload, restoreClipboard: settings.restoreClipboard || secret, secret: secret) {
        case .pasted:
            lastInsertion = LastInsertion(
                target: .frontmostApp, inserted: payload, paneLength: 0,
                app: NSWorkspace.shared.frontmostApplication?.bundleIdentifier, at: Date(),
                secret: passage.context.isSecure)
            return .pasted
        case .copiedOnly:
            // Nothing is lost: the pane keeps a copy.
            if !secret { paneText = DictationText.join(existing: paneText, new: text) }
            lastInsertion = nil
            return .copiedOnly
        }
    }

    /// "Scratch that" as a whole passage: take back the previous one.
    @MainActor
    private func scratchLastInsertion(final: Bool, passage: Passage) async {
        // Only a session that types into apps may take back what it typed
        // there: a link-started or pad session must never send Backspace to
        // another app (any app or web page can open the link).
        if passage.target != .frontmostApp, lastInsertion?.target == .frontmostApp {
            AppLog.warn("dictation", "scratch that from a pad session → the last passage went to an app, not removing")
            if final { finalMessage(String(localized: "Nothing to scratch"), session: passage.session) }
            return
        }
        // The passage to take back may still be queued behind an earlier
        // ⌘V (or not yet read by the app): Backspace now would delete the
        // text BEFORE it, and the paste would then land anyway. Wait for it.
        if lastInsertion?.target == .frontmostApp {
            let deadline = ContinuousClock.now + .seconds(5)
            while TextInserter.isPasteInFlight, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if TextInserter.isPasteInFlight || TextInserter.lastQueuedWasDiverted {
                // Pending, or never pasted at all (its app went away while it
                // waited): Backspace would delete the user's own text.
                AppLog.warn("dictation", "scratch that → the passage is not in the app, not removing")
                lastText = ""
                lastInsertion = nil
                if final { finalMessage(String(localized: "Couldn't remove the last passage"), session: passage.session) }
                return
            }
        }
        guard let last = lastInsertion, last.scratchable, Date().timeIntervalSince(last.at) < 180 else {
            if final { finalMessage(String(localized: "Nothing to scratch"), session: passage.session) }
            return
        }
        var removed = false
        switch last.target {
        case .pane:
            // Only if the pad still ends with that passage — the user may
            // have edited it by hand since.
            if paneText.hasSuffix(last.inserted), paneText.count >= last.paneLength {
                paneText = String(paneText.dropLast(last.paneLength))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                removed = true
            }
        case .frontmostApp:
            let sameApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == last.app
            if sameApp {
                removed = TextInserter.deleteBackward(characters: last.inserted.count)
            }
        }
        lastInsertion = nil
        AppLog.info("dictation", "scratch that → \(removed ? "removed \(last.inserted.count) chars" : "not possible")")
        let shown = last.secret ? "•••" : String(last.inserted.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        lastText = removed ? String(localized: "Scratched: “\(shown)…”") : ""
        if final { finalMessage(removed ? String(localized: "Removed the last passage") : String(localized: "Couldn't remove the last passage"), session: passage.session) }
    }

    // MARK: - Polish (optional text-model pass)

    @MainActor
    private func polish(_ text: String, passage: Passage) async -> String {
        let kind = uiPrefs.textEngine.supportsTextGeneration ? uiPrefs.textEngine : .localText
        if kind == .localText, !ModelCatalog.isInstalled(ModelCatalog.selected(.general)) {
            AppLog.warn("dictation", "polish skipped — the text model is not downloaded")
            return text
        }
        let backend = factory.backend(for: kind)
        let vocab = vocabularyTerms()
        // Context-aware prompt (app, register, text before the cursor). The
        // user's own prompt text, when customized, is appended as extra
        // instructions so their tweaks still apply.
        var system = DictationPrompt.system(tone: passage.tone, singleLine: passage.context.isSingleLine)
        let custom = settings.polishPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty, custom != DictationSettings.defaultPolishPrompt {
            system += "\nAdditional instructions from the user:\n" + custom
        }
        let systemPrompt = system
        let userPrompt = DictationPrompt.user(passage: text, context: passage.context, vocabulary: vocab,
                                              shareSurroundings: kind.isLocal)
        do {
            if await !backend.isReady {
                try await Self.withTimeout(seconds: 120) { try await backend.load(modelPath: nil) }
            }
            let maxTokens = min(1200, text.count / 2 + 120)
            let t0 = Date()
            // The polish is optional: when a background job has the text
            // model (Super reading a whole meeting holds it for minutes),
            // jump the queue, give up after a few seconds and deliver the
            // clean text rather than keep the user waiting.
            let out = try await GenerationQueue.$interactive.withValue(true) {
                try await GenerationQueue.$patience.withValue(Self.polishPatience) {
                    try await Self.withTimeout(seconds: 45) {
                        try await backend.generateText(systemInstruction: systemPrompt, userMessage: userPrompt, maxTokens: maxTokens)
                    }
                }
            }
            var trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            // A model that echoes the context is caught by the guard; strip a
            // quoted wrapper it sometimes adds.
            if trimmed.count > 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
                trimmed = String(trimmed.dropFirst().dropLast())
            }
            AppLog.info("dictation", String(format: "smart pass %d → %d chars in %.1fs",
                                            text.count, trimmed.count, Date().timeIntervalSince(t0)))
            // Self-corrections legitimately change words, so the in-order
            // overlap bar is lower than for a plain cleanup.
            return DictationText.acceptPolished(raw: text, polished: trimmed, minOverlap: 0.6) ? trimmed : text
        } catch is GenerationQueue.Busy {
            AppLog.info("dictation", "polish skipped — a background job has the text model; using clean text")
            return text
        } catch {
            AppLog.warn("dictation", "polish failed (\(error.localizedDescription)) — using raw text")
            return text
        }
    }

    /// How long the optional polish may wait for the engines before the
    /// passage goes out without it.
    static let polishPatience: TimeInterval = 4

    // MARK: - Style (rewrite a whole dictation)

    /// The style a session gets: the user's choice, except where a rewrite
    /// would be wrong — a password, a terminal or editor (verbatim rule).
    /// One-line fields keep it: chat composers report themselves as one,
    /// and a message or a list is exactly what goes there.
    @MainActor
    static func resolveStyle(_ chosen: DictationStyle, mode: DictationSettings.FormatMode,
                              context: DictationContext) -> DictationStyle {
        if context.isSecure || mode == .verbatim { return .off }
        return chosen
    }

    enum RewriteFailure: Error, Equatable { case modelMissing, busy, tooLong, rejected, failed }

    /// Whether `cancel(quiet:)` delivers what a styled session collected
    /// instead of dropping it. Only the quiet cancel (a key combo while the
    /// hotkey is held): Cancel pressed on purpose throws the dictation away.
    static func keepsStyledDraftOnCancel(quiet: Bool, style: DictationStyle, hasDraft: Bool) -> Bool {
        quiet && style != .off && hasDraft
    }

    /// Whether a final pass of `passageSession` may change the phase and
    /// show its notice: only while it is still the current session and its
    /// final pass is what the screen shows.
    /// A HUD notice takes over the phase, so it may only stand in for a
    /// phase with nothing running behind it.
    static func noticeMayReplace(_ phase: Phase) -> Bool {
        switch phase {
        case .idle, .message: return true
        case .listening, .transcribing, .inserting: return false
        }
    }

    static func ownsPhase(passageSession: Int, currentSession: Int, phase: Phase) -> Bool {
        passageSession == currentSession && (phase == .transcribing || phase == .inserting)
    }

    /// How long a rewrite may wait for a background job to free the text
    /// model. The user asked for this one, so it waits longer than polish.
    static let rewritePatience: TimeInterval = 20

    /// Rewrite `draft` in `style` with the text model.
    @MainActor
    func rewrite(_ draft: String, style: DictationStyle, session: Int? = nil) async -> Result<String, RewriteFailure> {
        guard style != .off else { return .success(draft) }
        guard DictationStyle.canRewrite(draft) else {
            AppLog.warn("dictation", "rewrite skipped — \(draft.count) chars is past the \(DictationStyle.maxDraftCharacters)-char limit")
            return .failure(.tooLong)
        }
        let kind = uiPrefs.textEngine.supportsTextGeneration ? uiPrefs.textEngine : .localText
        if kind == .localText, !ModelCatalog.isInstalled(ModelCatalog.selected(.general)) {
            AppLog.warn("dictation", "rewrite skipped — the text model is not downloaded")
            return .failure(.modelMissing)
        }
        if let session {
            restylingStyle = style
            restylingSession = session
            updateHUD()
        }
        defer {
            if let session, restylingSession == session {
                restylingStyle = nil
                restylingSession = nil
            }
        }
        let backend = factory.backend(for: kind)
        let system = style.systemPrompt
        let user = style.userPrompt(draft: draft, vocabulary: vocabularyTerms())
        let maxTokens = style.maxTokens(forDraft: draft)
        do {
            if await !backend.isReady {
                try await Self.withTimeout(seconds: 120) { try await backend.load(modelPath: nil) }
            }
            let t0 = Date()
            let out = try await GenerationQueue.$interactive.withValue(true) {
                try await GenerationQueue.$patience.withValue(Self.rewritePatience) {
                    try await Self.withTimeout(seconds: 90) {
                        try await backend.generateText(systemInstruction: system, userMessage: user, maxTokens: maxTokens)
                    }
                }
            }
            var text = DictationStyle.tidy(out, draft: draft)
            let ok = DictationStyle.accept(draft: draft, rewrite: text)
            if ok, style == .letter {
                text = DictationStyle.signed(text, name: UserDefaults.standard.string(forKey: "ui.myName"))
            }
            AppLog.info("dictation", String(format: "rewrite as %@: %d → %d chars in %.1fs%@",
                                            style.rawValue, draft.count, text.count,
                                            Date().timeIntervalSince(t0), ok ? "" : " — rejected, keeping the words as said"))
            return ok ? .success(text) : .failure(.rejected)
        } catch is GenerationQueue.Busy {
            AppLog.info("dictation", "rewrite skipped — a background job has the text model")
            return .failure(.busy)
        } catch {
            AppLog.warn("dictation", "rewrite failed (\(error.localizedDescription))")
            return .failure(.failed)
        }
    }

    /// The end of a styled session: write the collected words in the
    /// session's style and deliver the result. When the model can't, the
    /// words go out as said, with a notice saying why.
    @MainActor
    private func deliverStyled(_ draft: StyledDraft, passage: Passage) async {
        let source = draft.text
        guard !source.isEmpty else { endEmptyFinal(passage: passage); return }
        lastText = source
        let result = await rewrite(source, style: passage.style, session: passage.session)
        guard !cancelledSessions.contains(passage.session) else { return }
        switch result {
        case .success(let text):
            land(text, raw: draft.samples, final: true, passage: passage)
        case .failure(let why):
            land(source, raw: draft.samples, final: true, passage: passage, notice: Self.fallbackNotice(why))
        }
    }

    static func fallbackNotice(_ why: RewriteFailure) -> String {
        switch why {
        case .modelMissing: return String(localized: "Text model not downloaded — inserted as spoken")
        case .busy:         return String(localized: "Text model busy — inserted as spoken")
        case .tooLong:      return String(localized: "Too long to rewrite — inserted as spoken")
        case .rejected, .failed: return String(localized: "Couldn't rewrite — inserted as spoken")
        }
    }

    /// "Rewrite as…" on the scratch pad: the whole pad, in one go. Text
    /// dictated into the pad while the model writes is kept after the
    /// rewrite. Undo puts the pad back as it was.
    @MainActor
    func rewritePad(as style: DictationStyle) async {
        let original = paneText
        guard style != .off, padRewriting == nil,
              !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        padRewriting = style
        defer { padRewriting = nil }
        padNotice = nil
        let result = await rewrite(original, style: style)
        switch result {
        case .success(let text):
            // Only the part that was rewritten is replaced; the user may have
            // typed or dictated more meanwhile.
            guard paneText.hasPrefix(original) else {
                padNotice = String(localized: "The pad changed while writing — nothing replaced")
                return
            }
            let added = String(paneText.dropFirst(original.count))
            padBeforeRewrite = paneText
            paneText = added.isEmpty ? text : DictationText.join(existing: text, new: added)
            padAfterRewrite = paneText
        case .failure(let why):
            switch why {
            case .modelMissing: padNotice = String(localized: "Download the text model in Settings to rewrite")
            case .busy:         padNotice = String(localized: "The text model is busy — try again in a moment")
            case .tooLong:      padNotice = String(localized: "Too long to rewrite in one go — the pad is unchanged")
            case .rejected, .failed: padNotice = String(localized: "Couldn't rewrite this text — the pad is unchanged")
            }
        }
    }

    /// The pad right after the last rewrite. Undo is offered only while the
    /// pad still reads exactly that: once the user edits or dictates more,
    /// an undo would throw their new words away.
    private var padAfterRewrite: String?

    var canUndoPadRewrite: Bool { padBeforeRewrite != nil && padAfterRewrite == paneText }

    /// Put the pad back as it was before the last rewrite.
    @MainActor
    func undoPadRewrite() {
        guard canUndoPadRewrite, let before = padBeforeRewrite else { return }
        paneText = before
        padBeforeRewrite = nil
        padAfterRewrite = nil
        padNotice = nil
    }

    /// One line under the pad about the last rewrite that didn't happen.
    private(set) var padNotice: String?

    // MARK: - Edit selected text by voice

    /// The selection an edit session works on, read through Accessibility.
    /// There is no ⌘C fallback on purpose: a synthetic copy at the key press
    /// races the user's own ⌘C/⌘X (the key is a modifier too), puts their
    /// text through clipboard managers, and in editors copies a whole line
    /// when nothing is selected. Without Accessibility the edit cannot be
    /// checked before it is pasted, so it is not made.
    private struct EditRequest {
        /// Nil when the app had not built its Accessibility tree at the key
        /// press: read again at the release.
        let selection: String?
        let element: AXUIElement?
        let editable: Bool
        var range: CFRange? = nil
    }

    /// The dictation key while an edit holds the session (`duringEdit`), or
    /// the release that follows it. A press during the edit marks its release
    /// to be swallowed; that release, during the edit or after it, clears the
    /// mark. Returns true when the event is consumed. A mark left set would
    /// swallow the release of the next dictation and leave its mic open.
    @MainActor @discardableResult
    static func gateHotkey(_ event: HotkeyMonitor.Event, duringEdit: Bool, swallow: inout Bool) -> Bool {
        if duringEdit {
            if event == .pressed { swallow = true }
            if event == .released { swallow = false }
            return event != .otherKeyDown
        }
        guard event == .released, swallow else { return false }
        swallow = false
        return true
    }

    /// The selection the edit was written for is still the one selected:
    /// the same words in the same element, at the same place when the app
    /// reports where (both reads have a range).
    @MainActor
    static func selectionStillThere(original: String, originalRange: CFRange?,
                                    now: FocusedTextContext.Selection, nowRange: CFRange?) -> Bool {
        guard now == .text(original) else { return false }
        guard let a = originalRange, let b = nowRange else { return true }
        return a.location == b.location && a.length == b.length
    }

    enum EditStart: Equatable { case started, nothingSelected, refused }

    enum EditFailure: Error, Equatable { case modelMissing, busy, rejected, unchanged, failed }

    /// Terminals: ⌘V never replaces a selection there, it types at the
    /// prompt, and a selection ending in a line break would run a command.
    static let editRefusedBundles: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "io.alacritty", "com.github.wez.wezterm",
    ]

    /// The edit key: hold it with text selected, say the change, release.
    /// It always works as push-to-talk, whatever the dictation mode. A
    /// refusal is said at the release of a plain long press only: a tap or
    /// a combo (⌘C, ⌘V with the key as ⌘) stays silent, since the key is
    /// still a modifier everywhere else.
    @MainActor
    private func handleEditHotkey(_ event: HotkeyMonitor.Event) {
        AppLog.info("dictation", "edit key \(event) · phase=\(phase)")
        switch event {
        case .pressed:
            editPressedAt = Date()
            editCombo = false
            editRefusal = nil
            // Nothing happens until the key has been HELD a moment with no
            // other key: the edit key is still a modifier, and ⌘C / ⌘V with
            // it must not open the mic, warm the text model, ask an app for
            // its Accessibility tree or flash a notice.
            editHoldTimer?.cancel()
            editHoldTimer = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.editStartDelay * 1_000_000_000))
                guard let self, !Task.isCancelled, self.editPressedAt != nil, !self.editCombo else { return }
                guard self.canBegin else { return }
                let (start, refusal) = self.beginEdit()
                if start != .started { self.editRefusal = refusal }
            }
        case .otherKeyDown:
            editCombo = true
            editHoldTimer?.cancel()
            if phase == .listening, editSession == sessionID { cancel(quiet: true) }
        case .released:
            editHoldTimer?.cancel()
            let held = editPressedAt.map { Date().timeIntervalSince($0) } ?? 0
            editPressedAt = nil
            if let refusal = editRefusal {
                editRefusal = nil
                if held >= Self.holdThreshold, !editCombo { notice(refusal) }
                return
            }
            guard phase == .listening, editSession == sessionID else { return }
            if editCombo { cancel(quiet: true); return }
            captureSelectionAtRelease(session: sessionID)
            finish()
        }
    }

    /// How long the edit key is held before an edit starts.
    static let editStartDelay: TimeInterval = 0.3

    /// An app that had not exposed its selection at the start (its
    /// Accessibility tree was only just asked for) is read again now, while
    /// the user is still where they pressed the key: later, after the
    /// passages queued in front, they may have selected something else.
    @MainActor
    private func captureSelectionAtRelease(session: Int) {
        guard let request = editRequests[session], request.selection == nil,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == context.bundleId else { return }
        let read = FocusedTextContext.readSelection()
        if case .text(let selected) = read.selection {
            editRequests[session] = EditRequest(selection: selected, element: read.element, editable: read.editable, range: read.range)
        }
    }

    static let changedNotice = String(localized: "Changed — ⌘Z in the app undoes it",
                                      comment: "Dictation HUD: the selection was replaced by the edit")
    static let selectFirstNotice = String(localized: "Select the text to change first, then hold the edit key",
                                          comment: "Dictation HUD: the edit key was held with nothing selected")
    static let tooLongNotice = String(localized: "The selection is too long to change by voice (6,000 characters at most)",
                                      comment: "Dictation HUD: edit by voice refused a long selection")
    static let noSelectionAccessNotice = String(localized: "This app doesn't show its selection to Transcriberr, so it can't be changed by voice",
                                                comment: "Dictation HUD: the app does not expose its selected text through Accessibility")

    /// Start an edit of the focused app's selection. Returns why not, for
    /// the release to say.
    @MainActor
    func beginEdit() -> (EditStart, String?) {
        guard canBegin else { return (.refused, nil) }
        let front = NSWorkspace.shared.frontmostApplication
        if let id = front?.bundleIdentifier, Self.editRefusedBundles.contains(id) {
            return (.refused, String(localized: "Editing by voice doesn't work in a terminal"))
        }
        if DictationContext.capture(readText: false).isSecure {
            return (.refused, String(localized: "Editing by voice is off in password fields"))
        }
        // Edits always use the text model on this Mac: the selection is
        // often someone else's words (an email, a contract) and never goes
        // to a cloud engine. Checked before the mic opens.
        guard ModelCatalog.isInstalled(ModelCatalog.selected(.general)) else {
            return (.refused, Self.editFailureNotice(.modelMissing))
        }
        let read = FocusedTextContext.readSelection()
        let request: EditRequest
        switch read.selection {
        case .empty:
            return (.nothingSelected, Self.selectFirstNotice)
        case .text(let selected):
            if let refusal = Self.selectionRefusal(selected) { return (.refused, refusal) }
            request = EditRequest(selection: selected, element: read.element, editable: read.editable, range: read.range)
        case .unavailable:
            // Ask a Chromium/Electron app to build its tree; the selection
            // is read again when the key is released.
            if let pid = front?.processIdentifier { FocusedTextContext.requestAccessibilityTree(pid: pid) }
            request = EditRequest(selection: nil, element: nil, editable: false)
        }
        let before = sessionID
        begin(target: .frontmostApp, edit: true)
        guard sessionID != before, phase == .listening else { return (.refused, nil) }
        editRequests[sessionID] = request
        AppLog.info("dictation", "edit session: selection \(request.selection.map { "\($0.count) chars" } ?? "not exposed yet")\(read.editable ? "" : " (read-only)")")
        // Warm the text model while the user is still talking.
        let backend = factory.backend(for: .localText)
        Task { if await !backend.isReady { try? await backend.load(modelPath: nil) } }
        return (.started, nil)
    }

    /// Why a selection can't be edited, or nil.
    static func selectionRefusal(_ selection: String) -> String? {
        if !SelectionEdit.fits(selection) { return tooLongNotice }
        if SelectionEdit.hasAttachment(selection) {
            return String(localized: "The selection holds a picture or an attachment, which an edit would delete")
        }
        return nil
    }

    /// The final pass of an edit session: the recognized words are the
    /// instruction. Runs outside the pipeline (the model can take a minute),
    /// so a dictation started meanwhile is not held up behind it.
    @MainActor
    private func applyEdit(instruction recognized: String, passage: Passage) async {
        let session = passage.session
        guard !cancelledSessions.contains(session) else { return }
        guard let request = editRequests.removeValue(forKey: session) else {
            // Never leave the session on "Changing the selection".
            finalMessage(Self.editFailureNotice(.failed), session: session)
            return
        }
        // The microphone went mid-instruction: half an instruction is not
        // carried out.
        if let problem = sessionProblems.removeValue(forKey: session) {
            finalMessage(problem, session: session)
            return
        }
        let instruction = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else {
            finalMessage(String(localized: "Nothing heard", comment: "Dictation HUD: no speech was picked up"), session: session)
            return
        }
        // Still nothing at the release (`captureSelectionAtRelease`): the
        // app does not share its selection.
        guard let selection = request.selection else {
            finalMessage(Self.noSelectionAccessNotice, session: session)
            return
        }
        if let refusal = Self.selectionRefusal(selection) {
            finalMessage(refusal, session: session)
            return
        }
        lastText = instruction
        updateHUD()
        let maxTokens = SelectionEdit.maxTokens(forSelection: selection)
        let result = await generateEdit(selection: selection, instruction: instruction, maxTokens: maxTokens)
        guard !cancelledSessions.contains(session) else { return }
        switch result {
        case .success(let edited):
            await deliverEdit(edited, original: selection, request: request,
                              question: SelectionEdit.isQuestion(instruction), passage: passage)
        case .failure(let why):
            finalMessage(Self.editFailureNotice(why), session: session)
        }
    }

    static func editFailureNotice(_ why: EditFailure) -> String {
        switch why {
        case .modelMissing: return String(localized: "Download the text model in Settings to edit by voice")
        case .busy:         return String(localized: "The text model is busy — try the edit again in a moment")
        case .unchanged:    return String(localized: "Nothing to change — the selection is as it was")
        case .rejected, .failed: return String(localized: "Couldn't make that change — the selection is as it was")
        }
    }

    /// Ask the local text model for the edit. Never logs the text itself.
    @MainActor
    private func generateEdit(selection: String, instruction: String, maxTokens: Int) async -> Result<String, EditFailure> {
        guard ModelCatalog.isInstalled(ModelCatalog.selected(.general)) else { return .failure(.modelMissing) }
        let backend = factory.backend(for: .localText)
        let system = SelectionEdit.systemPrompt
        let user = SelectionEdit.userPrompt(selection: selection, instruction: instruction, vocabulary: vocabularyTerms())
        do {
            if await !backend.isReady {
                try await Self.withTimeout(seconds: 120) { try await backend.load(modelPath: nil) }
            }
            let t0 = Date()
            let out = try await GenerationQueue.$interactive.withValue(true) {
                try await GenerationQueue.$patience.withValue(Self.rewritePatience) {
                    try await Self.withTimeout(seconds: 90) {
                        try await backend.generateText(systemInstruction: system, userMessage: user, maxTokens: maxTokens)
                    }
                }
            }
            let edited = SelectionEdit.tidy(out, selection: selection)
            let verdict = SelectionEdit.judge(selection: selection, instruction: instruction, edited: edited, maxTokens: maxTokens)
            AppLog.info("dictation", String(format: "edit: %d → %d chars in %.1fs (%@)", selection.count, edited.count,
                                            Date().timeIntervalSince(t0), String(describing: verdict)))
            switch verdict {
            case .accept:    return .success(edited)
            case .unchanged: return .failure(.unchanged)
            case .reject:    return .failure(.rejected)
            }
        } catch is GenerationQueue.Busy {
            AppLog.info("dictation", "edit skipped — a background job has the text model")
            return .failure(.busy)
        } catch {
            AppLog.warn("dictation", "edit failed (\(error.localizedDescription))")
            return .failure(.failed)
        }
    }

    /// Paste the edit over the selection, but only over the SAME selection:
    /// the same app in front, the same field focused, no password field,
    /// the same text still selected, and a field that takes text. Anything
    /// else would replace text the user never chose, or claim a change that
    /// never happened; the edit goes to the Dictate pad instead.
    @MainActor
    private func deliverEdit(_ edited: String, original: String, request: EditRequest, question: Bool, passage: Passage) async {
        let session = passage.session
        let replacement = SelectionEdit.preservingEdges(of: original, edited)
        // A ⌘V still on its way (a newer dictation, Paste Last) would land
        // after this check and replace the selection first: let it land.
        let settle = ContinuousClock.now + .seconds(5)
        while TextInserter.isPasteInFlight, ContinuousClock.now < settle {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let now = FocusedTextContext.readSelection()
        var held: String?
        if question {
            held = String(localized: "That sounded like a question — the answer is in the Dictate pad")
        } else if let expected = passage.context.bundleId,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier != expected {
            held = String(localized: "You switched apps — the edit is in the Dictate pad")
        } else if DictationContext.capture(readText: false).isSecure {
            held = String(localized: "Password field — the edit is in the Dictate pad")
        } else if !Self.selectionStillThere(original: original, originalRange: request.range, now: now.selection, nowRange: now.range)
                    || !Self.sameElement(request.element, now.element) {
            held = String(localized: "The selection changed — the edit is in the Dictate pad")
        } else if !request.editable {
            held = String(localized: "This text can't be changed here — the edit is in the Dictate pad")
        }
        lastText = edited
        if let held {
            AppLog.warn("dictation", "edit not pasted (\(question ? "question" : "target, selection or field changed")) — kept in the pad")
            paneText = DictationText.join(existing: paneText, new: edited)
            playSound("Tink")
            editNotice(held, session: session)
            return
        }
        if session == sessionID, phase == .transcribing {
            phase = .inserting
            updateHUD()
        }
        let outcome = TextInserter.insert(replacement, restoreClipboard: settings.restoreClipboard)
        playSound("Tink")
        switch outcome {
        case .pasted:
            rememberLast(edited, session: session)
            // Kept for the spacing of the next passage, which may read the
            // field before this ⌘V lands. Not for "scratch that": Backspace
            // would delete the edit and not bring the original back; the
            // app's own ⌘Z is the way back.
            lastInsertion = LastInsertion(target: .frontmostApp, inserted: replacement, paneLength: 0,
                                          app: passage.context.bundleId, at: Date(), scratchable: false)
            editNotice(Self.changedNotice, session: session)
        case .copiedOnly:
            lastInsertion = nil
            paneText = DictationText.join(existing: paneText, new: edited)
            finalMessage(String(localized: "Copied — press ⌘V. Grant Accessibility to auto-insert."), session: session)
        }
    }

    /// An edit can finish a minute after its session, when a newer one has
    /// the HUD: its outcome must still be said, not dropped.
    @MainActor
    private func editNotice(_ text: String, session: Int) {
        if Self.ownsPhase(passageSession: session, currentSession: sessionID, phase: phase) {
            finalMessage(text, session: session)
        } else if Self.noticeMayReplace(phase) {
            showMessage(text)
        } else {
            padNotice = text
        }
    }

    private static func sameElement(_ a: AXUIElement?, _ b: AXUIElement?) -> Bool {
        guard let a, let b else { return false }
        return CFEqual(a, b)
    }

    // MARK: - Self-test (`TRANSCRIBERR_SELFTEST=dictedit`)

    /// What the edit key does, with `samples` standing in for the speech:
    /// the focused field's selection is read through Accessibility, the
    /// samples go through recognition, the text model and the checked paste
    /// exactly as a held edit key's would. The microphone and the hotkey are
    /// the only parts left out. Returns the notice the session ended with.
    @MainActor
    func selfTestEdit(samples: [Float], timeout: TimeInterval = 180) async -> String {
        guard canBegin else { return "busy" }
        let read = FocusedTextContext.readSelection()
        guard case .text(let selected) = read.selection else { return "no selection (\(read.selection))" }
        sessionID &+= 1
        let session = sessionID
        editSession = session
        target = .frontmostApp
        context = DictationContext.capture(readText: false)
        activeMode = .verbatim
        activeStyle = .off
        editRequests[session] = EditRequest(selection: selected, element: read.element, editable: read.editable, range: read.range)
        phase = .transcribing
        updateHUD()
        enqueue(samples, final: true, passage: currentPassage(session: session))
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
            switch phase {
            case .message(let m): return m
            case .idle: return "idle"
            case .listening, .transcribing, .inserting: continue
            }
        }
        return "timeout"
    }

    // MARK: - Paste last dictation

    /// A session's passages make up one "last dictation"; the next
    /// session starts a new one.
    @MainActor
    private func rememberLast(_ text: String, session: Int) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        // A late edit of an older session never replaces a newer dictation.
        if let newer = lastDictationSession, newer > session { return }
        if lastDictationSession == session, let previous = lastDictation {
            lastDictation = DictationText.join(existing: previous, new: t)
        } else {
            lastDictation = t
        }
        lastDictationSession = session
    }

    /// Insert the last dictation again where the cursor is now: after a
    /// paste that went to the wrong place, or to use the same words twice.
    /// From the menu bar or Shortcuts (which can give it a keyboard
    /// shortcut). Never from a `transcriberr://` link: any web page can
    /// open one, and would get the last dictation typed into the page.
    /// Paste Last can run: something to paste and nothing on its way (it
    /// would land in the middle of a dictation, or over the selection an
    /// edit is about to replace).
    var canPasteLast: Bool {
        !(lastDictation ?? "").isEmpty && !pastingLast && Self.noticeMayReplace(phase) && pendingPasses == 0
    }

    /// Returns false when nothing was inserted.
    @MainActor
    @discardableResult
    func pasteLastDictation() async -> Bool {
        guard let text = lastDictation, !text.isEmpty else {
            notice(String(localized: "Nothing dictated yet"))
            return false
        }
        guard canPasteLast else {
            AppLog.info("dictation", "paste last refused — a dictation is in progress")
            return false
        }
        pastingLast = true
        defer { pastingLast = false }
        // The keys of the shortcut that ran this may still be down; a held
        // ⌥ would turn the paste into ⌥⌘V. The menu also needs a moment to
        // close and give the focus back to the app.
        let deadline = Date().addingTimeInterval(1.5)
        while Self.modifiersHeld, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard Self.noticeMayReplace(phase), pendingPasses == 0 else { return false }   // a session began meanwhile
        if NSApp.isActive && paneVisible {
            paneText = DictationText.join(existing: paneText, new: text)
            return true
        }
        if DictationContext.capture(readText: false).isSecure {
            notice(String(localized: "Not pasted into a password field"))
            return false
        }
        let preceding = settings.spacing == .auto ? FocusedTextContext.textBeforeCaret() : nil
        let payload = DictationText.forInsertion(text, spacing: settings.spacing, preceding: preceding)
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        AppLog.info("dictation", "paste last dictation (\(text.count) chars) into \(app ?? "?")")
        switch TextInserter.insert(payload, restoreClipboard: settings.restoreClipboard) {
        case .pasted:
            // "Scratch that" can take it back like any other passage.
            lastInsertion = LastInsertion(target: .frontmostApp, inserted: payload, paneLength: 0, app: app, at: Date())
            return true
        case .copiedOnly:
            notice(String(localized: "Copied — press ⌘V. Grant Accessibility to auto-insert."))
            return false
        }
    }

    /// The last dictation on the clipboard, as an ordinary copy.
    @MainActor
    func copyLastDictation() {
        guard let text = lastDictation, !text.isEmpty else {
            notice(String(localized: "Nothing dictated yet"))
            return
        }
        TextInserter.copyOnly(text)
        notice(String(localized: "Last dictation copied"))
    }

    /// A notice that never stands in for a live session's phase.
    @MainActor
    private func notice(_ text: String) {
        if Self.noticeMayReplace(phase) { showMessage(text) }
    }

    private static var modifiersHeld: Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        return !flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty
    }

    // MARK: - History

    /// Every dictation becomes a normal Recording in the "Dictation" folder:
    /// playable, re-transcribable with another engine, searchable via the KB.
    @MainActor
    private func saveHistory(samples: [Float], seconds: Double, text: String) {
        do {
            try store(samples: samples, seconds: seconds, text: text,
                      versionLabel: settings.engine.storedName + " · dictation")
        } catch {
            AppLog.error("dictation", "history save failed: \(error.localizedDescription)")
        }
    }

    /// "Save to library" from the scratch pad. The entry carries half a
    /// second of silence as its audio so it behaves like every other
    /// recording (player, waveform, export) instead of a special case.
    @MainActor
    func saveScratchPad() {
        let text = paneText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        do {
            let silence = [Float](repeating: 0, count: Int(UtteranceCapture.sampleRate / 2))
            try store(samples: silence, seconds: 0.5, text: text, versionLabel: "Dictation scratch pad")
            // A notice replaces the phase. Over a live session that left the
            // microphone open behind a screen that said idle.
            let saved = String(localized: "Saved to Library → Dictation")
            if Self.noticeMayReplace(phase) { showMessage(saved) } else { padNotice = saved }
        } catch {
            AppLog.error("dictation", "scratch pad save failed: \(error.localizedDescription)")
            lastError = error.localizedDescription
        }
    }

    @MainActor
    private func store(samples: [Float], seconds: Double, text: String, versionLabel: String) throws {
        let url = try Self.writeWav(samples)
        let recording = Recording(
            title: DictationText.title(for: text),
            audioPath: url.path,
            durationSeconds: seconds,
            transcribedWithBackend: settings.engine.rawValue
        )
        recording.runBackend = settings.engine.rawValue
        recording.runLanguages = settings.languages.sorted().joined(separator: ",")
        do {
            try repository.save(recording)
        } catch {
            // Inserted before the failing save: left in the main context it
            // would be written by the next save of anything, as an
            // untitled-looking row with no transcript, outside the Dictation
            // folder.
            try? repository.delete(recording)
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        do {
            let segment = Segment(startSeconds: 0, endSeconds: seconds, text: text)
            try repository.appendSegments([segment], to: recording)
            let folder = try repository.folders().first(where: \.isDictation)
                ?? (try repository.createFolder(named: Folder.dictationName, allowReserved: true))
            try repository.move(recording, to: folder)
        } catch {
            // Saved already: a failure here would leave a row with no
            // transcript, or one outside the Dictation folder (in All, among
            // meetings).
            // Take the whole entry back.
            try? repository.delete(recording)
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        // The entry is complete by now; a missing version row is not worth
        // losing the dictation over.
        do {
            try repository.snapshotVersion(
                of: recording, engineId: settings.engine.rawValue, engineLabel: versionLabel)
        } catch {
            AppLog.warn("dictation", "history version snapshot failed: \(error.localizedDescription)")
        }
    }

    private static func writeWav(_ samples: [Float]) throws -> URL {
        let dir = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcriberr/Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = f.string(from: Date())
        let suffix = String(UUID().uuidString.prefix(4))
        let url = dir.appendingPathComponent("Dictation_\(stamp)-\(suffix).wav")
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: UtteranceCapture.sampleRate,
                                channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw NSError(domain: "Dictation", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Cannot allocate WAV buffer")])
        }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        try file.write(from: buf)
        return url
    }

    // MARK: - Helpers

    private func vocabularyTerms() -> [String] {
        userVocabularyTerms() + settings.activeLearnedSpellings
    }

    private func userVocabularyTerms() -> [String] {
        prompts.vocabulary(for: settings.languages)
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Learning names

    /// Re-harvest names from every transcript in the library; runs at
    /// launch and on demand. The library is read off the main thread, on a
    /// context of its own: reading every recording's segments on the main
    /// context froze the window for most of a second at every launch (the
    /// field report's hang in `refreshLearnedTerms`).
    @MainActor
    func refreshLearnedTerms() {
        let existing = userVocabularyTerms()
        let store = repository.container
        Task.detached(priority: .utility) { [weak self] in
            let t0 = Date()
            let items: [(recording: UUID, text: String)]
            do {
                items = try Self.transcriptTexts(in: store)
            } catch {
                AppLog.warn("dictation", "learn names: could not read library (\(error.localizedDescription))")
                return
            }
            let terms = VocabularyHarvester.harvest(items, existingVocabulary: existing)
            await self?.storeLearnedTerms(terms, from: items.count, since: t0)
        }
    }

    /// Every recording's transcript as one text, read on a new context.
    nonisolated static func transcriptTexts(in store: ModelContainer) throws -> [(recording: UUID, text: String)] {
        try RecordingRepository(context: ModelContext(store)).all().map { rec in
            (rec.id, rec.segments.sorted { $0.startSeconds < $1.startSeconds }.map(\.text).joined(separator: "\n"))
        }
    }

    @MainActor
    private func storeLearnedTerms(_ terms: [VocabularyHarvester.Term], from transcripts: Int, since t0: Date) {
        settings.learnedTerms = terms
        settings.learnedAt = Date()
        AppLog.info("dictation", String(format: "learned %d names from %d transcripts in %.2fs",
                                        terms.count, transcripts, Date().timeIntervalSince(t0)))
    }

    /// Capitalized words / acronyms in a passage that no vocabulary knows yet.
    @MainActor
    private func suggestNames(from text: String) {
        let known = Set((userVocabularyTerms() + settings.learnedTerms.map(\.spelling)).map(VocabularyHarvester.key))
        var seen = Set<String>()
        suggestedNames = VocabularyHarvester.candidates(in: text).filter { cand in
            let k = VocabularyHarvester.key(cand)
            guard k.count >= 3, !known.contains(k), !settings.dismissedTermKeys.contains(k), !seen.contains(k) else { return false }
            seen.insert(k)
            return true
        }
    }

    /// Promote a spelling into the permanent (all-languages) vocabulary.
    @MainActor
    func addToVocabulary(_ term: String) {
        let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let k = VocabularyHarvester.key(t)
        let current = prompts.vocabulary
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !current.contains(where: { VocabularyHarvester.key($0) == k }) {
            prompts.vocabulary = (current + [t]).joined(separator: ", ")
        }
        suggestedNames.removeAll { VocabularyHarvester.key($0) == k }
        settings.learnedTerms.removeAll { $0.key == k }
    }

    @MainActor
    func dismissSuggestion(_ term: String) {
        let k = VocabularyHarvester.key(term)
        settings.dismissedTermKeys.insert(k)
        suggestedNames.removeAll { VocabularyHarvester.key($0) == k }
    }

    /// A passage for a password field that the chosen engine would upload.
    @MainActor
    static func mustRefuseSecure(_ context: DictationContext, engine: BackendFactory.Kind) -> Bool {
        context.isSecure && !engine.isLocal
    }

    /// Whole-utterance speech gate (mirror of the live captioner's).
    nonisolated static func hasSpeech(_ samples: [Float]) -> Bool {
        var sumSq: Float = 0
        var peak: Float = 0
        for s in samples {
            sumSq += s * s
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
        }
        let rms = (sumSq / Float(max(1, samples.count))).squareRoot()
        return UtteranceCapture.isVoiced(rms: rms, peak: peak)
    }

    /// A final pass with nothing to insert. When a pause flush already
    /// delivered this session's words, the session ends the way a
    /// successful one does — the Tink and the brief result strip. "Nothing
    /// heard" after a 0.4 s silent tail, right after the words have visibly
    /// landed, is a false alarm (the most common one in the log).
    @MainActor
    private func endEmptyFinal(passage: Passage) {
        editRequests[passage.session] = nil
        let problem = sessionProblems.removeValue(forKey: passage.session)
        guard deliveredSessions.remove(passage.session) != nil else {
            finalMessage(problem ?? String(localized: "Nothing heard", comment: "Dictation HUD: no speech was picked up"),
                         session: passage.session)
            return
        }
        AppLog.info("dictation", "silent tail after a delivered flush — ending as success")
        playSound("Tink")
        if let problem {
            finalMessage(problem, session: passage.session)
        } else if Self.ownsPhase(passageSession: passage.session, currentSession: sessionID, phase: phase) {
            phase = .idle
            updateHUD(showResultBriefly: true)
        }
    }

    /// Outcome notice for a FINAL pass. Skipped once a newer session has
    /// the screen — a notice must never stop an active capture, nor end a
    /// newer session that is still being recognized.
    @MainActor
    private func finalMessage(_ text: String, session: Int) {
        guard Self.ownsPhase(passageSession: session, currentSession: sessionID, phase: phase) else {
            AppLog.info("dictation", "notice suppressed (session active): \(text)")
            return
        }
        showMessage(text)
    }

    @MainActor
    private func showMessage(_ text: String) {
        messageTask?.cancel()
        phase = .message(text)
        updateHUD()
        messageTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard let self, !Task.isCancelled, self.isMessage(self.phase) else { return }
            self.phase = .idle
            self.updateHUD()
        }
    }

    @MainActor
    private func updateHUD(showResultBriefly: Bool = false) {
        guard let hud else { return }
        guard settings.showHUD else { hud.hide(); return }
        switch phase {
        case .idle:
            if showResultBriefly, target == .frontmostApp, !lastText.isEmpty {
                hud.show()
                hud.hide(after: 1.6)
            } else {
                hud.hide()
            }
        case .message:
            hud.show()
            hud.hide(after: 2.4)
        case .listening, .transcribing, .inserting:
            // Pane-targeted sessions are visible in the window already.
            if target == .pane && NSApp.isActive { hud.hide() } else { hud.show() }
        }
    }

    @MainActor
    private func playSound(_ name: String) {
        guard settings.playSounds else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    /// Wall-clock guard for native calls that don't observe cancellation.
    ///
    /// Unstructured on purpose: a task group awaits ALL its children before
    /// it returns or throws, so a native call that ignores cancellation would
    /// keep the "timeout" waiting for exactly the hang it is meant to bound,
    /// and every later passage queued behind it. The abandoned operation is left
    /// to finish (or not) on its own.
    private static func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        _ op: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        let race = TimeoutRace<T>()
        return try await withCheckedThrowingContinuation { continuation in
            race.arm(continuation)
            let work = Task {
                do { race.finish(.success(try await op())) }
                catch { race.finish(.failure(error)) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if race.finish(.failure(ASRError.chunkTimeout)) { work.cancel() }
            }
        }
    }

    /// First result wins; the continuation resumes exactly once.
    nonisolated private final class TimeoutRace<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?

        func arm(_ c: CheckedContinuation<T, Error>) {
            lock.lock(); continuation = c; lock.unlock()
        }

        @discardableResult
        func finish(_ result: Result<T, Error>) -> Bool {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(with: result)
            return c != nil
        }
    }
}

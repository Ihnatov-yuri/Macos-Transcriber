import Foundation
import Observation

/// Dictation preferences. Process-wide like the other store classes;
/// the controller reads them at the moment a session starts, so a change
/// in Settings applies to the NEXT utterance without a restart.
///
/// Declared without actor isolation for the same `_SwiftData_SwiftUI`
/// reason as every other `@Observable` store in the app.
@Observable
nonisolated final class DictationSettings: @unchecked Sendable {

    /// Modifier keys that can act as the global dictation key. Modifier-only
    /// hotkeys never collide with an app's own shortcuts, and a *right-hand*
    /// modifier is rarely used on its own — the same choice Wispr Flow and
    /// Superwhisper make.
    enum Hotkey: String, CaseIterable, Sendable {
        case rightOption, rightCommand, rightControl, rightShift, fn, off

        var label: String {
            switch self {
            case .rightOption:  return String(localized: "Right ⌥ Option", comment: "Dictation hotkey: the Option key on the right side")
            case .rightCommand: return String(localized: "Right ⌘ Command", comment: "Dictation hotkey: the Command key on the right side")
            case .rightControl: return String(localized: "Right ⌃ Control", comment: "Dictation hotkey: the Control key on the right side")
            case .rightShift:   return String(localized: "Right ⇧ Shift", comment: "Dictation hotkey: the Shift key on the right side")
            case .fn:           return String(localized: "fn / 🌐 Globe", comment: "Dictation hotkey: the fn / Globe key")
            case .off:          return String(localized: "Off", comment: "Dictation hotkey: no hotkey")
            }
        }

        /// Short glyph for badges and the HUD.
        var glyph: String {
            switch self {
            case .rightOption:  return "R⌥"
            case .rightCommand: return "R⌘"
            case .rightControl: return "R⌃"
            case .rightShift:   return "R⇧"
            case .fn:           return "FN"
            case .off:          return "—"
            }
        }

        /// Hardware key code delivered in `flagsChanged` events.
        var keyCode: UInt16? {
            switch self {
            case .rightOption:  return 61
            case .rightCommand: return 54
            case .rightControl: return 62
            case .rightShift:   return 60
            case .fn:           return 63
            case .off:          return nil
            }
        }
    }

    enum Mode: String, CaseIterable, Sendable {
        /// Press and hold the key; release to transcribe and insert.
        case hold
        /// Tap to start, tap again to stop (text is flushed at every pause,
        /// so long hands-free dictation appears paragraph by paragraph) —
        /// and holding the key still works as push-to-talk.
        case toggle

        var label: String {
            switch self {
            case .hold:   return String(localized: "Hold to talk")
            case .toggle: return String(localized: "Tap to start / stop (hold also works)")
            }
        }
    }

    enum Spacing: String, CaseIterable, Sendable {
        /// Look at what's left of the caret (Accessibility API): a space
        /// only after a word, a capital only at a sentence start. Falls back
        /// to `trailingSpace` where the app doesn't expose its text.
        case auto
        /// "Hello world. " — consecutive dictations chain naturally.
        case trailingSpace
        /// " Hello world." — for inserting into the middle of existing text.
        case leadingSpace
        case none

        var label: String {
            switch self {
            case .auto:          return String(localized: "Automatic (reads the text around the cursor)", comment: "Dictation spacing option")
            case .trailingSpace: return String(localized: "Add a space after")
            case .leadingSpace:  return String(localized: "Add a space before")
            case .none:          return String(localized: "No extra spacing")
            }
        }
    }

    /// How a passage is shaped before insertion, chosen per target app.
    enum FormatMode: String, CaseIterable, Codable, Sendable {
        /// Recognizer output untouched (terminals, code editors, search boxes).
        case verbatim
        /// Deterministic only: vocabulary, destutter, spoken commands,
        /// self-corrections. Sub-second.
        case clean
        /// Clean, then a text-model pass that formats for the app and the text
        /// around the cursor (tone, continuity, lists). Adds 2–4 s.
        case smart

        var label: String {
            switch self {
            case .verbatim: return String(localized: "Verbatim", comment: "Dictation format mode: text exactly as recognized")
            case .clean:    return String(localized: "Clean (deterministic)", comment: "Dictation format mode: fillers removed by rules")
            case .smart:    return String(localized: "Smart (context-aware)", comment: "Dictation format mode: the text model formats it")
            }
        }
    }

    enum Tone: String, CaseIterable, Codable, Sendable {
        case auto, casual, neutral, formal
        var label: String {
            switch self {
            case .auto:    return String(localized: "Match the app", comment: "Dictation tone: follow the app the text goes into")
            case .casual:  return String(localized: "Casual", comment: "Dictation tone")
            case .neutral: return String(localized: "Neutral", comment: "Dictation tone")
            case .formal:  return String(localized: "Formal", comment: "Dictation tone")
            }
        }
    }

    /// Per-app rule: bundle identifier (exact or prefix ending in ".") → mode.
    struct AppRule: Codable, Identifiable, Equatable, Sendable {
        var id = UUID()
        var bundleId: String
        var name: String
        var mode: FormatMode
        var tone: Tone = .auto
    }

    /// Sensible starting rules — editable in Settings.
    static let defaultAppRules: [AppRule] = [
        AppRule(bundleId: "com.apple.Terminal",        name: "Terminal",     mode: .verbatim),
        AppRule(bundleId: "com.googlecode.iterm2",     name: "iTerm2",       mode: .verbatim),
        AppRule(bundleId: "dev.warp.Warp-Stable",      name: "Warp",         mode: .verbatim),
        AppRule(bundleId: "com.mitchellh.ghostty",     name: "Ghostty",      mode: .verbatim),
        AppRule(bundleId: "com.apple.dt.Xcode",        name: "Xcode",        mode: .verbatim),
        AppRule(bundleId: "com.microsoft.VSCode",      name: "VS Code",      mode: .verbatim),
        AppRule(bundleId: "com.todesktop.230313mzl4w4u92", name: "Cursor",   mode: .verbatim),
        AppRule(bundleId: "com.jetbrains.",            name: "JetBrains IDEs", mode: .verbatim),
        AppRule(bundleId: "com.sublimetext.",          name: "Sublime Text", mode: .verbatim),
        AppRule(bundleId: "com.tinyspeck.slackmacgap", name: "Slack",        mode: .smart, tone: .casual),
        AppRule(bundleId: "com.apple.MobileSMS",       name: "Messages",     mode: .smart, tone: .casual),
        AppRule(bundleId: "net.whatsapp.WhatsApp",     name: "WhatsApp",     mode: .smart, tone: .casual),
        AppRule(bundleId: "ru.keepcoder.Telegram",     name: "Telegram",     mode: .smart, tone: .casual),
        AppRule(bundleId: "com.hnc.Discord",           name: "Discord",      mode: .smart, tone: .casual),
        AppRule(bundleId: "com.apple.mail",            name: "Mail",         mode: .smart, tone: .formal),
        AppRule(bundleId: "com.microsoft.Outlook",     name: "Outlook",      mode: .smart, tone: .formal),
        AppRule(bundleId: "com.readdle.smartemail-macos", name: "Spark",     mode: .smart, tone: .formal),
        AppRule(bundleId: "com.apple.Notes",           name: "Notes",        mode: .smart, tone: .neutral),
        AppRule(bundleId: "com.apple.Pages",           name: "Pages",        mode: .smart, tone: .neutral),
        AppRule(bundleId: "com.microsoft.Word",        name: "Word",         mode: .smart, tone: .neutral),
    ]

    static let defaultPolishPrompt = """
    You are a dictation editor. You receive ONE short passage of speech-to-text \
    output. Return the same passage as clean written text: fix punctuation, \
    casing and sentence boundaries; remove hesitation fillers and false \
    starts; keep the speaker's wording, language, meaning and length. Never \
    answer, summarize, translate, or add anything. Output only the text.
    """

    private let defaults = UserDefaults.standard
    private enum Key {
        static let hotkey            = "dictation.hotkey"
        static let editHotkey        = "dictation.editHotkey"
        static let mode              = "dictation.mode"
        static let engine            = "dictation.engine"
        static let languages         = "dictation.languages"
        static let polish            = "dictation.polish"
        static let polishPrompt      = "dictation.polishPrompt"
        static let spokenCommands    = "dictation.spokenCommands"
        static let destutter         = "dictation.destutter"
        static let applyVocabulary   = "dictation.applyVocabulary"
        static let spacing           = "dictation.spacing"
        static let restoreClipboard  = "dictation.restoreClipboard"
        static let keepHistory       = "dictation.keepHistory"
        static let showMenuBar       = "dictation.showMenuBar"
        static let showHUD           = "dictation.showHUD"
        static let urlActions        = "dictation.urlActions"
        static let pauseFlushSeconds = "dictation.pauseFlushSeconds"
        static let playSounds        = "dictation.playSounds"
        static let appRules          = "dictation.appRules"
        static let readContext       = "dictation.readContext"
        static let selfCorrections   = "dictation.selfCorrections"
        static let languageFromContext = "dictation.languageFromContext"
        static let defaultMode       = "dictation.defaultMode"
        static let useLearnedTerms   = "dictation.useLearnedTerms"
        static let learnedTerms      = "dictation.learnedTerms"
        static let learnedAt         = "dictation.learnedAt"
        static let dismissedTerms    = "dictation.dismissedTerms"
        static let livePreview       = "dictation.livePreview"
        static let onboarded         = "dictation.onboarded"
        static let voiceProcessing   = "dictation.voiceProcessing"
        static let style             = "dictation.style"
    }

    var hotkey: Hotkey { didSet { defaults.set(hotkey.rawValue, forKey: Key.hotkey) } }
    /// Edit by voice: hold this key with text selected and say the change.
    /// Off by default, and never the dictation key itself.
    var editHotkey: Hotkey { didSet { defaults.set(editHotkey.rawValue, forKey: Key.editHotkey) } }
    /// The edit key that is in use: off when it is the dictation key.
    var activeEditHotkey: Hotkey { Self.effectiveEditKey(editHotkey, dictation: hotkey) }
    static func effectiveEditKey(_ edit: Hotkey, dictation: Hotkey) -> Hotkey { edit == dictation ? .off : edit }
    var mode: Mode { didSet { defaults.set(mode.rawValue, forKey: Key.mode) } }
    /// Speech engine for dictation. Anything `supportsLive` — batch decode of
    /// one utterance is even cheaper than a live chunk.
    var engine: BackendFactory.Kind { didSet { defaults.set(engine.rawValue, forKey: Key.engine) } }
    /// Empty = auto-detect.
    var languages: Set<String> { didSet { defaults.set(Array(languages), forKey: Key.languages) } }
    /// The languages Settings and the menu bar menu offer, after Auto-detect.
    static let languageOptions = ["English", "Dutch", "Ukrainian", "German", "French", "Spanish", "Italian", "Portuguese", "Polish", "Arabic"]
    /// Run the utterance through the text engine before inserting.
    /// Off by default: it costs seconds and can rewrite.
    var polish: Bool { didSet { defaults.set(polish, forKey: Key.polish) } }
    var polishPrompt: String { didSet { defaults.set(polishPrompt, forKey: Key.polishPrompt) } }
    /// "new paragraph", "comma", "question mark" … become punctuation.
    var spokenCommands: Bool { didSet { defaults.set(spokenCommands, forKey: Key.spokenCommands) } }
    /// Deterministic filler/stutter collapse (same pass presets use).
    var destutter: Bool { didSet { defaults.set(destutter, forKey: Key.destutter) } }
    /// Canonical spellings from Settings → Style & Vocabulary.
    var applyVocabulary: Bool { didSet { defaults.set(applyVocabulary, forKey: Key.applyVocabulary) } }
    var spacing: Spacing { didSet { defaults.set(spacing.rawValue, forKey: Key.spacing) } }
    /// Put whatever was on the clipboard back after the paste lands.
    var restoreClipboard: Bool { didSet { defaults.set(restoreClipboard, forKey: Key.restoreClipboard) } }
    /// Save every dictation as a Recording in the "Dictation" folder.
    var keepHistory: Bool { didSet { defaults.set(keepHistory, forKey: Key.keepHistory) } }
    var showMenuBar: Bool { didSet { defaults.set(showMenuBar, forKey: Key.showMenuBar) } }
    var showHUD: Bool { didSet { defaults.set(showHUD, forKey: Key.showHUD) } }
    /// `transcriberr://dictate/…` links start and stop dictation. Their
    /// text always goes to the Dictate screen, never into another app, so
    /// this is on by default.
    var urlActions: Bool { didSet { defaults.set(urlActions, forKey: Key.urlActions) } }
    /// Toggle mode: silence (seconds) after speech that flushes a passage.
    var pauseFlushSeconds: Double { didSet { defaults.set(pauseFlushSeconds, forKey: Key.pauseFlushSeconds) } }
    var playSounds: Bool { didSet { defaults.set(playSounds, forKey: Key.playSounds) } }
    /// Per-app formatting rules (see `FormatMode`).
    var appRules: [AppRule] {
        didSet {
            if let data = try? JSONEncoder().encode(appRules) { defaults.set(data, forKey: Key.appRules) }
        }
    }
    /// Mode for apps without a rule. `polish` (legacy toggle) maps onto this.
    var defaultMode: FormatMode { didSet { defaults.set(defaultMode.rawValue, forKey: Key.defaultMode) } }
    /// Read the text around the cursor (Accessibility) for spacing,
    /// language, and the smart pass.
    var readContext: Bool { didSet { defaults.set(readContext, forKey: Key.readContext) } }
    /// "send it Monday, no, Tuesday" → "send it Tuesday" (deterministic).
    var selfCorrections: Bool { didSet { defaults.set(selfCorrections, forKey: Key.selfCorrections) } }
    /// With language on auto, hint the recognizer with the language of the
    /// text already in the field.
    var languageFromContext: Bool { didSet { defaults.set(languageFromContext, forKey: Key.languageFromContext) } }

    /// Names harvested from the library's transcripts (see VocabularyHarvester).
    var learnedTerms: [VocabularyHarvester.Term] {
        didSet {
            if let data = try? JSONEncoder().encode(learnedTerms) { defaults.set(data, forKey: Key.learnedTerms) }
        }
    }
    var learnedAt: Date? { didSet { defaults.set(learnedAt, forKey: Key.learnedAt) } }
    /// Learned terms the user rejected — never suggested or applied again.
    var dismissedTermKeys: Set<String> {
        didSet { defaults.set(Array(dismissedTermKeys), forKey: Key.dismissedTerms) }
    }
    /// Apply learned names automatically (vocabulary canonicalization + smart pass).
    var useLearnedTerms: Bool { didSet { defaults.set(useLearnedTerms, forKey: Key.useLearnedTerms) } }
    /// Show provisional text while still speaking (periodic decode of the
    /// audio so far — no extra model).
    var livePreview: Bool { didSet { defaults.set(livePreview, forKey: Key.livePreview) } }
    /// First-run setup completed (or dismissed).
    var onboarded: Bool { didSet { defaults.set(onboarded, forKey: Key.onboarded) } }
    /// Run the microphone through Apple's voice-processing unit (echo
    /// cancellation, noise suppression, AGC) while dictating. Off by default:
    /// bringing the unit up costs ~1 s at the start of every passage, and
    /// macOS turns other apps down while it exists. Independent of the
    /// recorder's noise-suppression setting.
    var voiceProcessing: Bool { didSet { defaults.set(voiceProcessing, forKey: Key.voiceProcessing) } }
    /// Rewrite each whole dictation as a message, a letter or bullets
    /// (text model). Sticky until changed; off = the words as said.
    var style: DictationStyle { didSet { defaults.set(style.rawValue, forKey: Key.style) } }

    /// Learned spellings that are still active.
    var activeLearnedSpellings: [String] {
        guard useLearnedTerms else { return [] }
        return learnedTerms.filter { !dismissedTermKeys.contains($0.key) }.map(\.spelling)
    }

    /// The rule for a bundle identifier: exact match first, then the longest
    /// prefix rule (a bundleId ending in ".").
    func rule(for bundleId: String?) -> AppRule? {
        guard let bundleId, !bundleId.isEmpty else { return nil }
        if let exact = appRules.first(where: { $0.bundleId == bundleId }) { return exact }
        return appRules
            .filter { $0.bundleId.hasSuffix(".") && bundleId.hasPrefix($0.bundleId) }
            .max { $0.bundleId.count < $1.bundleId.count }
    }

    init() {
        hotkey = Hotkey(rawValue: defaults.string(forKey: Key.hotkey) ?? "") ?? .rightOption
        editHotkey = Hotkey(rawValue: defaults.string(forKey: Key.editHotkey) ?? "") ?? .off
        mode = Mode(rawValue: defaults.string(forKey: Key.mode) ?? "") ?? .hold
        engine = BackendFactory.Kind(rawValue: defaults.string(forKey: Key.engine) ?? "") ?? .parakeet
        languages = Set((defaults.array(forKey: Key.languages) as? [String]) ?? ["English"])
        polish = defaults.bool(forKey: Key.polish)
        let storedPrompt = defaults.string(forKey: Key.polishPrompt) ?? ""
        polishPrompt = storedPrompt.isEmpty ? Self.defaultPolishPrompt : storedPrompt
        spokenCommands = (defaults.object(forKey: Key.spokenCommands) as? Bool) ?? true
        destutter = (defaults.object(forKey: Key.destutter) as? Bool) ?? true
        applyVocabulary = (defaults.object(forKey: Key.applyVocabulary) as? Bool) ?? true
        spacing = Spacing(rawValue: defaults.string(forKey: Key.spacing) ?? "") ?? .auto
        restoreClipboard = (defaults.object(forKey: Key.restoreClipboard) as? Bool) ?? true
        keepHistory = defaults.bool(forKey: Key.keepHistory)
        showMenuBar = (defaults.object(forKey: Key.showMenuBar) as? Bool) ?? true
        showHUD = (defaults.object(forKey: Key.showHUD) as? Bool) ?? true
        urlActions = (defaults.object(forKey: Key.urlActions) as? Bool) ?? true
        if let data = defaults.data(forKey: Key.appRules),
           let rules = try? JSONDecoder().decode([AppRule].self, from: data) {
            appRules = rules
        } else {
            appRules = Self.defaultAppRules
        }
        defaultMode = FormatMode(rawValue: defaults.string(forKey: Key.defaultMode) ?? "")
            ?? (defaults.bool(forKey: Key.polish) ? .smart : .clean)
        readContext = (defaults.object(forKey: Key.readContext) as? Bool) ?? true
        selfCorrections = (defaults.object(forKey: Key.selfCorrections) as? Bool) ?? true
        languageFromContext = (defaults.object(forKey: Key.languageFromContext) as? Bool) ?? true
        if let data = defaults.data(forKey: Key.learnedTerms),
           let terms = try? JSONDecoder().decode([VocabularyHarvester.Term].self, from: data) {
            learnedTerms = terms
        } else {
            learnedTerms = []
        }
        learnedAt = defaults.object(forKey: Key.learnedAt) as? Date
        dismissedTermKeys = Set((defaults.array(forKey: Key.dismissedTerms) as? [String]) ?? [])
        useLearnedTerms = (defaults.object(forKey: Key.useLearnedTerms) as? Bool) ?? true
        livePreview = (defaults.object(forKey: Key.livePreview) as? Bool) ?? true
        onboarded = defaults.bool(forKey: Key.onboarded)
        voiceProcessing = defaults.bool(forKey: Key.voiceProcessing)
        style = DictationStyle(rawValue: defaults.string(forKey: Key.style) ?? "") ?? .off
        let storedPause = defaults.double(forKey: Key.pauseFlushSeconds)
        pauseFlushSeconds = storedPause > 0 ? min(4, max(0.8, storedPause)) : 1.5
        playSounds = (defaults.object(forKey: Key.playSounds) as? Bool) ?? true

        // Sanitize: the stored engine must be able to transcribe a single
        // utterance quickly (rules out the dual-engine merge and the
        // text-only engines).
        if !engine.supportsLive { engine = .parakeet }
    }
}

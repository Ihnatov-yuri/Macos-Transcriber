import AppIntents
import AppKit

/// Shortcuts / Siri actions. They run inside the app process without
/// activating it, so the app in front keeps focus and receives the text —
/// unlike the URL scheme, which brings Transcriberr forward.
struct StartDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Dictation"
    static let description = IntentDescription("Start listening; the passage is inserted where the cursor is when you stop.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let c = AppContainer.shared?.dictation else { throw DictationIntentError.notRunning }
        c.begin(target: .frontmostApp)
        return .result()
    }
}

struct StopDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Dictation & Insert"
    static let description = IntentDescription("Stop listening and insert the recognized text.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let c = AppContainer.shared?.dictation else { throw DictationIntentError.notRunning }
        c.finish()
        return .result()
    }
}

struct ToggleDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Dictation"
    static let description = IntentDescription("Start dictating, or stop and insert if already listening.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let c = AppContainer.shared?.dictation else { throw DictationIntentError.notRunning }
        c.toggle(target: .frontmostApp)
        return .result()
    }
}

struct CancelDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Cancel Dictation"
    static let description = IntentDescription("Stop listening and discard the audio.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let c = AppContainer.shared?.dictation else { throw DictationIntentError.notRunning }
        c.cancel()
        return .result()
    }
}

struct PasteLastDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Paste Last Dictation"
    static let description = IntentDescription("Insert the last dictation again where the cursor is.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let c = AppContainer.shared?.dictation else { throw DictationIntentError.notRunning }
        guard await c.pasteLastDictation() else { throw DictationIntentError.nothingPasted }
        return .result()
    }
}

enum DictationIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notRunning
    case nothingPasted
    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notRunning: return "Transcriberr isn't running yet — open it once, then try again."
        case .nothingPasted: return "Nothing was pasted: no dictation yet, a dictation is still running, or the cursor is in a password field."
        }
    }
}

/// Pre-made shortcuts with Siri phrases; they show up in the Shortcuts app
/// under Transcriberr without any setup.
struct TranscriberrShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleDictationIntent(),
            phrases: ["Toggle dictation in \(.applicationName)", "Dictate with \(.applicationName)"],
            shortTitle: "Toggle Dictation",
            systemImageName: "mic"
        )
        AppShortcut(
            intent: StartDictationIntent(),
            phrases: ["Start dictation in \(.applicationName)"],
            shortTitle: "Start Dictation",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: StopDictationIntent(),
            phrases: ["Stop dictation in \(.applicationName)"],
            shortTitle: "Stop & Insert",
            systemImageName: "text.cursor"
        )
        AppShortcut(
            intent: PasteLastDictationIntent(),
            phrases: ["Paste last dictation in \(.applicationName)"],
            shortTitle: "Paste Last Dictation",
            systemImageName: "doc.on.clipboard"
        )
        AppShortcut(
            intent: CancelDictationIntent(),
            phrases: ["Cancel dictation in \(.applicationName)"],
            shortTitle: "Cancel Dictation",
            systemImageName: "xmark.circle"
        )
    }
}

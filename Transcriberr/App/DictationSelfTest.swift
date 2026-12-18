import AppKit
import AVFoundation

/// Edit by voice and Paste Last Dictation end to end, in the running app,
/// without a microphone or a hotkey:
///
///   say -o instruction.wav --data-format=LEF32@16000 "make it shorter"
///   open -n <Transcriberr.app> --env TRANSCRIBERR_SELFTEST=dictedit \
///        --env TRANSCRIBERR_SELFTEST_WAV=instruction.wav \
///        --env TRANSCRIBERR_SELFTEST_OUT=<file>
///
/// It opens a window with a text view, selects its text and runs the
/// recorded instruction through recognition, the text model and the
/// checked paste (`DictationController.selfTestEdit`). Then it checks the
/// text was replaced, that the edit key with nothing selected starts no
/// session, and that Paste Last Dictation inserts the edit again at the
/// caret. PASS/FAIL lines go to the out file. Test-host mode keeps the
/// library, hotkeys and log apart (see `AppContainer.selfTest`).
/// The app comes to the front for the paste: it is a real ⌘V.
@MainActor
enum DictationSelfTest {
    static let original = "Hi team, the report for Kaiko is going to be two days late because the client data came in on Tuesday and it was incomplete. I'll send the draft on Thursday evening."

    private static var window: NSWindow?

    static func start() {
        let env = ProcessInfo.processInfo.environment
        let out = env["TRANSCRIBERR_SELFTEST_OUT"].map { URL(fileURLWithPath: $0) }
        var lines: [String] = []
        func finish(code: Int32) -> Never {
            if let out {
                do { try lines.joined(separator: "\n").appending("\n").write(to: out, atomically: true, encoding: .utf8) }
                catch { AppLog.error("selftest", "cannot write \(out.path): \(error.localizedDescription)") }
            }
            AppLog.info("selftest", "exit \(code)")
            exit(code)
        }
        func check(_ ok: Bool, _ what: String) { lines.append("\(ok ? "PASS" : "FAIL"): \(what)") }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000_000)
            lines.append("TIMEOUT: no outcome after 300 s")
            finish(code: 3)
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let path = env["TRANSCRIBERR_SELFTEST_WAV"], let samples = loadSamples(path) else {
                lines.append("FAIL: no readable TRANSCRIBERR_SELFTEST_WAV")
                finish(code: 2)
            }
            guard let dictation = AppContainer.shared?.dictation else {
                lines.append("FAIL: no app container")
                finish(code: 2)
            }
            guard HotkeyMonitor.isTrusted() else {
                lines.append("FAIL: this build has no Accessibility access (sign it as scripts/package.sh does)")
                finish(code: 2)
            }
            let view = makeWindow()

            // 1. Nothing selected: the edit key starts nothing.
            view.setSelectedRange(NSRange(location: 5, length: 0))
            try? await Task.sleep(nanoseconds: 400_000_000)
            let (empty, refusal) = dictation.beginEdit()
            check(empty == .nothingSelected && refusal == DictationController.selectFirstNotice,
                  "edit key with only a caret starts nothing (\(empty))")

            // 2. The edit replaces the selection.
            view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
            try? await Task.sleep(nanoseconds: 400_000_000)
            let t0 = Date()
            let notice = await dictation.selfTestEdit(samples: samples)
            lines.append(String(format: "INFO: edit ended in %.1f s with: %@", Date().timeIntervalSince(t0), notice))
            // The paste is read asynchronously by the text view.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let edited = view.string
            lines.append("INFO: instruction heard: \(dictation.lastText == edited ? "(shown: the edit)" : dictation.lastText)")
            lines.append("INFO: text now: \(edited)")
            check(notice == DictationController.changedNotice, "the HUD says the selection was changed")
            check(edited != original && !edited.isEmpty, "the selection was replaced")
            check(!edited.contains(original), "the original was not left beside the edit")
            check(dictation.lastDictation == edited.trimmingCharacters(in: .whitespacesAndNewlines),
                  "the edit is the last dictation")

            // 3. Paste Last Dictation inserts it again at the caret.
            let before = view.string
            view.setSelectedRange(NSRange(location: (before as NSString).length, length: 0))
            try? await Task.sleep(nanoseconds: 300_000_000)
            await dictation.pasteLastDictation()
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let after = view.string
            check(after.hasPrefix(before) && after.count > before.count
                  && after.hasSuffix(dictation.lastDictation ?? "\u{0}"),
                  "Paste Last Dictation inserts it again at the caret")

            // 4. A selection changed while the model writes is never pasted
            //    over: the edit goes to the Dictate pad.
            view.string = original
            let firstSentence = (original as NSString).range(of: "incomplete.").upperBound
            view.setSelectedRange(NSRange(location: 0, length: firstSentence))
            try? await Task.sleep(nanoseconds: 300_000_000)
            let padBefore = dictation.paneText
            let moved = Task { @MainActor in
                // Recognition takes a fraction of a second, the model seconds.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                view.setSelectedRange(NSRange(location: firstSentence + 1, length: 10))
            }
            let notice2 = await dictation.selfTestEdit(samples: samples)
            _ = await moved.value
            try? await Task.sleep(nanoseconds: 800_000_000)
            check(notice2 == String(localized: "The selection changed — the edit is in the Dictate pad"),
                  "a selection changed during the edit is reported (\(notice2))")
            check(view.string == original, "the text was left alone")
            check(dictation.paneText.count > padBefore.count, "the edit went to the Dictate pad")

            let failed = lines.contains { $0.hasPrefix("FAIL") }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            finish(code: failed ? 1 : 0)
        }
    }

    private static func makeWindow() -> NSTextView {
        let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 560, height: 240),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Transcriberr self-test: edit by voice"
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        view.isRichText = false
        view.string = original
        view.font = .systemFont(ofSize: 14)
        w.contentView = scroll
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        window = w
        return view
    }

    /// 16 kHz mono float samples from a WAV (`say --data-format=LEF32@16000`).
    private static func loadSamples(_ path: String) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { return nil }
        do { try file.read(into: input) } catch { return nil }
        let capacity = AVAudioFrameCount(Double(file.length) * 16_000 / file.processingFormat.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, let data = output.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }
}

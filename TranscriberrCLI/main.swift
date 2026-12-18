import AppKit
import Foundation
@preconcurrency import AVFoundation
import FluidAudio
import WhisperKit

// CLI test harness for the Transcriberr pipeline: recording, decoding,
// transcription, diarization, text models, the knowledge base, backups and
// migrations. `main()` below dispatches the commands; `transcriberrcli help`
// lists them.
//
// The commands exercise the same code the app uses (WavRecorder,
// AudioDecoder, TranscriptionRunner, …) so a green CLI run means that layer
// is healthy independent of the SwiftUI / SwiftData stack.

let args = CommandLine.arguments
let command = args.count > 1 ? args[1] : "help"

func usage() {
    print("""
    transcriberrcli — audio pipeline smoke tests

    USAGE
      transcriberrcli record [seconds]     capture seconds (default 5) from the mic
      transcriberrcli meetingmove [seconds]
                                            meeting capture (mic + call audio) that loses its mic
                                            halfway: checks the recording carries on into the same
                                            files, then deletes them (default 12 s)
      transcriberrcli decode <file>        decode to 16k mono Float32 and chunk it
      transcriberrcli noisesup <file>      run the offline noise-suppression pass
      transcriberrcli transcribe <file> [--json] [--language Dutch]
                                           Parakeet v3 ASR on any audio file (downloads models on first run);
                                           --json prints only JSON with word-level start/end times
      transcriberrcli diarize <list.tsv> <outdir> [speakers]
                                            the app's diarizer (diar.engine, fallback, foldScraps) on
                                            "<id>\t<audio>" lines; writes <id>.rttm + timing.tsv
      transcriberrcli context <when|file> [minutes]  the calendar invite a recording at that time would use
      transcriberrcli bench [score <backend> [engA engB]] [--dir <dir>]  the user's checked references; score an engine on them
      transcriberrcli vocab <file.txt> [Language]
                                            dry-run the vocabulary spelling pass on a transcript
                                            (app vocabulary; prints every change)
      transcriberrcli kb <subcommand>      query the knowledge base (read-only) — `kb help` for details
      transcriberrcli mcp                  serve the knowledge base over MCP (stdio, for LLM clients)
      transcriberrcli restore-backups [--dry-run]
                                            re-inject ~/Documents/Transcriberr Backups into the live
                                            store — fills in anything missing after a crash/corrupt
                                            store/accidental delete; never overwrites what's already there
      transcriberrcli migrate-audio [--dry-run]
                                            one-time migration: transcode existing WAV recordings
                                            (+ mic/sys sidecars) to AAC, verified before the WAV is
                                            deleted, updates each Recording's audioPath
      transcriberrcli migrate-echo [--dry-run]
                                            one-time backfill: rerun offline echo cancellation on
                                            every meeting recording made before v2.5.2, replacing
                                            the live-gated mix with a properly echo-cancelled one
      transcriberrcli voice enroll|score|show
                                            voice print: enroll from audio (or a meeting's mic via
                                            --me), score a meeting's tracks against it
      transcriberrcli uk-model [status|update]
                                            Parakeet UK: installed release vs Hugging Face; update
                                            fetches the newest and switches to it
      transcriberrcli virtualmic [seconds]  Transcriberr Microphone driver check: a tone through the
                                            hidden feed device, recorded back from the microphone
                                            (silent; quit Transcriberr first)
      transcriberrcli help                 this message

    DIAGNOSTICS
      transcriberrcli run <file> [speakers] [backend] [engineA] [engineB] [Language]
                                            the app's whole pipeline headlessly; TSV of segments
      transcriberrcli whisper <file> [Language]   Whisper ASR on a file
      transcriberrcli langid <file> [window-sec]  language of each window
      transcriberrcli aec <base>           offline echo cancellation of <base>.mic/.sys tracks
      transcriberrcli superdiar <file>     Super-mode diarization on a file
      transcriberrcli refinalize <file>    rerun the finalize pass on a saved run dump
      transcriberrcli brief <file>         the meeting brief for a transcript
      transcriberrcli gentest              text model smoke test (three concurrent generations)
      transcriberrcli dictstyle <message|letter|bullets|all> <text|@file>  dictation rewrite styles on a draft (local text model)
      transcriberrcli dictedit "<instruction>" <text|@file>  edit-by-voice on a selection (local text model, the app's prompt and guard)
      transcriberrcli ask <question> [--include-archive]  ask your meetings, on-device (read-only)
      transcriberrcli organize <request>   which recordings belong in a folder or tag, with the evidence (read-only;
                                           nothing is moved), e.g. organize "put the missing meetings in Blits"
      transcriberrcli models [download <id>]  the text models: installed or not; download one
      transcriberrcli textbench <calls.jsonl> [model-id]
                                            replay logged text calls on a text model; JSON timing lines
      transcriberrcli whisperbench <placement> <Language> <files…>
                                            Whisper compute placement benchmark
      transcriberrcli whisperloop <meeting.m4a> <seconds> <model-id> [fallbacks]
                                            Whisper word-loop check at one moment of a meeting

    Each command exits 0 on success, non-zero on failure.
    """)
}

@MainActor
func cmdRecord(seconds: Double) async -> Int32 {
    print("[record] capturing \(seconds)s of audio…")

    // Pre-flight TCC. A command-line tool can't present the microphone
    // permission dialog, so if status is .notDetermined, calling
    // requestAccess() inside the recorder would hang forever. Fail fast with
    // guidance instead. (The GUI app CAN show the dialog, so this only
    // affects the headless harness.)
    let status = AVCaptureDevice.authorizationStatus(for: .audio)
    if status != .authorized {
        print("""
        [record] ❌ microphone not authorized for this CLI (status=\(status.rawValue)).
                 A command-line tool can't show the permission prompt. Grant it once:
                   • System Settings → Privacy & Security → Microphone → enable your Terminal app
                 Then re-run. (The GUI app prompts on its own and is unaffected.)
        """)
        return 2
    }

    let rec = WavRecorder()
    do {
        try await rec.start()
    } catch {
        print("[record] ❌ start failed: \(error.localizedDescription)")
        return 1
    }

    let started = Date()
    while Date().timeIntervalSince(started) < seconds {
        try? await Task.sleep(nanoseconds: 100_000_000)
        let s = rec.elapsedMs / 1000
        FileHandle.standardOutput.write("\r  elapsed \(s)s  level=\(String(format: "%.3f", rec.level))".data(using: .utf8)!)
    }
    print("")

    let url: URL?
    do {
        url = try await rec.stop()
    } catch {
        print("[record] ❌ stop failed: \(error.localizedDescription)")
        return 1
    }
    guard let url else {
        print("[record] ❌ no output URL")
        return 1
    }
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    let size = (attrs?[.size] as? Int64) ?? 0
    print("[record] ✓ wrote \(url.path) (\(size) bytes)")

    // Sanity: 5 seconds at 16 kHz mono Float32 ≈ 5 × 16000 × 4 = 320 KB plus
    // 44 bytes of WAV header. Anything under 100 KB means the tap never
    // delivered audio.
    let expectedMin = Int64(seconds * 16_000 * 4 * 0.5)   // 50% margin
    if size < expectedMin {
        print("[record] ❌ output suspiciously small (expected ≥ \(expectedMin) bytes)")
        return 2
    }
    return 0
}

/// See `MeetingMoveCheck`. Needs the shell to hold the System Audio
/// Recording permission; otherwise the app's self-test launch runs it.
@MainActor
func cmdMeetingMove(seconds: Double) async -> Int32 {
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
        print("[meetingmove] ❌ microphone not authorized for this CLI — see `record`")
        return 2
    }
    let outcome = await MeetingMoveCheck.run(seconds: seconds)
    for line in outcome.lines { print("[meetingmove] \(line)") }
    return outcome.ok ? 0 : 1
}

@MainActor
func cmdDecode(path: String) async -> Int32 {
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    print("[decode] reading \(url.lastPathComponent)…")
    let decoder = AudioDecoder()
    do {
        let (samples, chunks, duration) = try await decoder.decodeAndChunk(file: url)
        print("[decode] ✓ \(samples.count) samples, \(String(format: "%.2f", duration))s, \(chunks.count) chunks")
        for (i, c) in chunks.prefix(3).enumerated() {
            print("  chunk[\(i)] \(String(format: "%.1f", c.startSeconds))s–\(String(format: "%.1f", c.endSeconds))s (\(c.samples.count) samples)")
        }
        return 0
    } catch {
        print("[decode] ❌ \(error.localizedDescription)")
        return 1
    }
}

@MainActor
func cmdNoiseSup(path: String) async -> Int32 {
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    let decoder = AudioDecoder()
    do {
        let raw = try await decoder.decodeAll(file: url)
        print("[noisesup] decoded \(raw.count) samples; running NoiseSuppressor…")
        let cleaned = NoiseSuppressor.process(samples: raw, sampleRate: AudioDecoder.sampleRate)
        print("[noisesup] ✓ in=\(raw.count) out=\(cleaned.count)")
        return cleaned.isEmpty ? 1 : 0
    } catch {
        print("[noisesup] ❌ \(error.localizedDescription)")
        return 1
    }
}

@MainActor
func cmdTranscribe(path: String, json: Bool = false, language: String? = nil) async -> Int32 {
    // With --json, stdout carries only the JSON document; progress goes to stderr.
    func say(_ line: String) {
        if json { FileHandle.standardError.write((line + "\n").data(using: .utf8)!) } else { print(line) }
    }
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    say("[asr] decoding \(url.lastPathComponent)…")
    let decoder = AudioDecoder()
    let samples: [Float]
    do {
        samples = try await decoder.decodeAll(file: url)
    } catch {
        say("[asr] ❌ decode failed: \(error.localizedDescription)")
        return 1
    }
    let seconds = Double(samples.count) / 16_000
    say("[asr] \(samples.count) samples (\(String(format: "%.1f", seconds))s). Loading Parakeet v3 (first run downloads ~1 GB)…")
    let hint = language.flatMap { ParakeetBackend.languageHint(from: [$0]) }
    if let language, hint == nil { say("[asr] unknown --language '\(language)', using auto-detect") }

    do {
        let models = try await AsrModels.downloadAndLoad(version: .v3) { p in
            if !json {
                FileHandle.standardOutput.write("\r  download/load \(Int(p.fractionCompleted * 100))%".data(using: .utf8)!)
            }
        }
        if !json { print("") }
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        var state = try TdtDecoderState()
        let t0 = Date()
        let result = try await manager.transcribe(samples, decoderState: &state, language: hint)
        let dt = Date().timeIntervalSince(t0)
        say("[asr] ✓ \(String(format: "%.2f", dt))s compute, confidence \(String(format: "%.2f", result.confidence))")
        if json {
            let doc = TranscriptJSON(text: result.text, confidence: result.confidence, durationS: seconds,
                                     language: hint?.rawValue, timings: result.tokenTimings ?? [])
            print(try doc.encoded())
        } else {
            print("──────────────────────────────────────────")
            print(result.text)
            print("──────────────────────────────────────────")
        }
        return result.text.isEmpty ? 2 : 0
    } catch {
        say("[asr] ❌ \(error)")
        return 1
    }
}

/// Benchmark entry: DiarizationRunner exactly as the runner's pre-pass calls
/// it (no voice print, so foldScraps without scores), one RTTM per line.
@MainActor
func cmdDiarize(list: String, outDir: String, speakers: Int) async -> Int32 {
    let out = URL(fileURLWithPath: NSString(string: outDir).expandingTildeInPath)
    let runner = DiarizationRunner()
    let decoder = AudioDecoder()
    do {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var timing = ""
        for line in try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let samples = try await decoder.decodeAll(file: URL(fileURLWithPath: parts[1]))
            let seconds = Double(samples.count) / 16_000
            let t0 = Date()
            let diar = DiarizationRunner.foldScraps(try await runner.run(samples: samples, numClusters: speakers))
            let elapsed = Date().timeIntervalSince(t0)
            let rttm = diar.map {
                String(format: "SPEAKER %@ 1 %.3f %.3f <NA> <NA> %@ <NA> <NA>\n",
                       parts[0], $0.startSeconds, $0.endSeconds - $0.startSeconds, $0.speakerId)
            }.joined()
            try rttm.write(to: out.appendingPathComponent("\(parts[0]).rttm"), atomically: true, encoding: .utf8)
            timing += "\(parts[0])\t\(DiarizationRunner.engine.rawValue)\t\(String(format: "%.1f", seconds))\t\(String(format: "%.2f", elapsed))\n"
            print("[diarize] \(parts[0]) \(Int(seconds)) s → \(String(format: "%.1f", elapsed)) s, \(Set(diar.map(\.speakerId)).count) speakers")
        }
        try timing.write(to: out.appendingPathComponent("timing.tsv"), atomically: true, encoding: .utf8)
        return 0
    } catch {
        print("[diarize] ❌ \(error)")
        return 1
    }
}

/// End-to-end test of the diarized-transcription path: FluidAudio diarizer →
/// Parakeet with token timings → speaker labeling → turn coalescing → name
/// inference. Mirrors the app's TranscriptionRunner finalize logic.
@MainActor
func cmdSuperDiar(path: String) async -> Int32 {
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    let decoder = AudioDecoder()
    let samples: [Float]
    do { samples = try await decoder.decodeAll(file: url) } catch {
        print("[superdiar] ❌ decode: \(error.localizedDescription)"); return 1
    }
    print("[superdiar] \(String(format: "%.1f", Double(samples.count) / 16_000))s of audio")

    do {
        // Diarize.
        let diar = OfflineDiarizerManager(config: OfflineDiarizerConfig())
        try await diar.prepareModels()
        let dResult = try await diar.process(audio: samples)
        let regions = dResult.segments.map { seg -> (start: Double, end: Double, spk: String) in
            (Double(seg.startTimeSeconds), Double(seg.endTimeSeconds), seg.speakerId)
        }
        let speakers = Set(regions.map(\.spk))
        print("[superdiar] diarizer: \(regions.count) regions, \(speakers.count) speakers")

        // Transcribe with timings.
        let models = try await AsrModels.downloadAndLoad(version: .v3)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        var state = try TdtDecoderState()
        let result = try await manager.transcribe(samples, decoderState: &state, language: nil)
        guard let timings = result.tokenTimings, !timings.isEmpty else {
            print("[superdiar] ❌ no token timings"); return 2
        }

        // Label by midpoint (same logic as ParakeetBackend.labelSpeakers).
        func spkFor(_ mid: Double) -> String {
            var best: (String, Double)? = nil
            for r in regions {
                if mid >= r.start && mid <= r.end { return r.spk }
                let d = mid < r.start ? r.start - mid : mid - r.end
                if best == nil || d < best!.1 { best = (r.spk, d) }
            }
            return best?.0 ?? "?"
        }
        var turns: [(spk: String, text: String)] = []
        for t in timings {
            let spk = spkFor((t.startTime + t.endTime) / 2)
            if var last = turns.last, last.spk == spk {
                last.text += t.token
                turns[turns.count - 1] = last
            } else {
                turns.append((spk, t.token))
            }
        }
        // Name inference (same regex as DiarizationRunner).
        let rx = try NSRegularExpression(pattern: #"\b(?:I'?m|I am|My name is|This is)\s+([A-Z][a-zA-Z]{1,30})\b"#)
        var names: [String: String] = [:]
        print("──────────────────────────────────────────")
        for turn in turns {
            let text = turn.text.replacingOccurrences(of: "▁", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if names[turn.spk] == nil,
               let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let r = Range(m.range(at: 1), in: text) {
                names[turn.spk] = String(text[r])
            }
            print("\(names[turn.spk] ?? turn.spk): \(text)")
        }
        print("──────────────────────────────────────────")
        print("[superdiar] inferred names: \(names)")
        return 0
    } catch {
        print("[superdiar] ❌ \(error)")
        return 1
    }
}

/// Whisper large-v3 via WhisperKit — same engine the app's Whisper backend
/// uses. First run downloads ~3 GB from HuggingFace.
@MainActor
func cmdWhisper(path: String, language: String? = nil) async -> Int32 {
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    let decoder = AudioDecoder()
    let samples: [Float]
    do { samples = try await decoder.decodeAll(file: url) } catch {
        print("[whisper] ❌ decode: \(error.localizedDescription)"); return 1
    }
    print("[whisper] \(String(format: "%.1f", Double(samples.count) / 16_000))s of audio; loading large-v3 (first run downloads ~3 GB)…")
    do {
        let config = WhisperKitConfig(model: "large-v3", verbose: false, prewarm: true)
        let pipe = try await WhisperKit(config)
        var options = DecodingOptions()
        options.task = .transcribe
        options.temperature = 0
        options.language = language
        let t0 = Date()
        let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
        let text = results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        print("[whisper] ✓ \(String(format: "%.1f", Date().timeIntervalSince(t0)))s compute")
        print("──────────────────────────────────────────")
        print(text)
        print("──────────────────────────────────────────")
        return text.isEmpty ? 2 : 0
    } catch {
        print("[whisper] ❌ \(error)")
        return 1
    }
}

/// Time Whisper's whole-track reading per chip placement.
///   whisperbench <ane|gpu|split|encgpu|dual|dual2|dual3> <Language> <file> [file…]
/// Files are read concurrently, as Super reads a meeting's two tracks.
/// The dual modes load two Whisper copies, first file on the first:
/// dual = ane + gpu, dual2 = ane + encgpu, dual3 = split + ane.
/// Each file's text goes to <file>.<placement>.txt.
func cmdWhisperBench(placement: String, language: String, paths: [String]) async -> Int32 {
    let decoder = AudioDecoder()
    var tracks: [(String, [Float])] = []
    for p in paths {
        let url = URL(fileURLWithPath: NSString(string: p).expandingTildeInPath)
        do { tracks.append((url.path, try await decoder.decodeAll(file: url))) } catch {
            print("decode failed: \(p): \(error.localizedDescription)"); return 1
        }
    }
    let backends: [WhisperBackend]
    switch placement {
    case "dual": backends = [WhisperBackend(placement: .ane), WhisperBackend(placement: .gpu)]
    case "dual2": backends = [WhisperBackend(placement: .ane), WhisperBackend(placement: .encgpu)]
    case "dual3": backends = [WhisperBackend(placement: .split), WhisperBackend(placement: .ane)]
    default:
        guard let pl = WhisperBackend.Placement(rawValue: placement) else { print("unknown placement"); return 64 }
        backends = [WhisperBackend(placement: pl)]
    }
    let tl = Date()
    do { for b in backends { try await b.load(modelPath: nil) } } catch {
        print("load failed: \(error)"); return 1
    }
    print(String(format: "load %.1fs", Date().timeIntervalSince(tl)))
    let audio = tracks.map { Double($0.1.count) / 16_000 }.reduce(0, +)
    let t0 = Date()
    // At most `parallel` files at once: with 20 short clips read together,
    // every one runs past Whisper's decode budget and each comes back empty
    // with no error. Override with TRANSCRIBERR_BENCH_PARALLEL.
    let parallel = max(1, Int(ProcessInfo.processInfo.environment["TRANSCRIBERR_BENCH_PARALLEL"] ?? "") ?? 2)
    print("reading \(tracks.count) file(s), \(min(parallel, tracks.count)) at a time")
    let results = await withTaskGroup(of: (Int, Result<String, Error>, Double).self) { group in
        var next = 0
        func submit() {
            let i = next
            let t = tracks[i]
            let b = backends[min(i, backends.count - 1)]
            next += 1
            group.addTask {
                let s = Date()
                do {
                    let r = try await b.transcribeTimedSegments(samples: t.1, languages: [language])
                    return (i, .success(r.text), Date().timeIntervalSince(s))
                } catch {
                    return (i, .failure(error), Date().timeIntervalSince(s))
                }
            }
        }
        while next < min(parallel, tracks.count) { submit() }
        var out: [(Int, Result<String, Error>, Double)] = []
        for await r in group {
            out.append(r)
            if next < tracks.count { submit() }
        }
        return out.sorted { $0.0 < $1.0 }
    }
    let wall = Date().timeIntervalSince(t0)
    var failed = 0
    for (i, result, secs) in results {
        let path = tracks[i].0 + ".\(placement).txt"
        switch result {
        case .success(let text):
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
            print(String(format: "track %d: %.0fs audio in %.1fs, %d chars → %@", i,
                         Double(tracks[i].1.count) / 16_000, secs, text.count, path))
        case .failure(let error):
            // No .txt: an empty file would read as "Whisper heard nothing".
            failed += 1
            try? FileManager.default.removeItem(atPath: path)
            print(String(format: "track %d: FAILED after %.1fs: %@ (%@)", i, secs,
                         error.localizedDescription, tracks[i].0))
        }
    }
    print(String(format: "WALL %.1fs for %.0fs of audio (%.2fx realtime)", wall, audio, audio / wall))
    if failed > 0 { print("\(failed) of \(tracks.count) file(s) FAILED"); return 1 }
    return 0
}

/// Replays a file the way live captions read it, one second at a time, and
/// prints every phrase: its top speech probability, words and text. Shows
/// what the live speech check would drop at any threshold.
@MainActor
func cmdLiveCheck(path: String, language: String, gainDB: Float, quiet: Bool) async -> Int32 {
    do {
        var audio = try AudioDecoder.decodeViaAudioFile(URL(fileURLWithPath: path))
        if gainDB != 0 {
            let g = pow(10, gainDB / 20)
            for i in audio.indices { audio[i] *= g }
        }
        let backend = BackendFactory(prompts: PromptStore(), apiKeys: APIKeyStore()).backend(for: .parakeetUK)
        try await backend.load(modelPath: nil)
        let vad = try await VadManager()
        let sr = LiveTranscriber.sampleRate
        var pending: [Float] = []
        var at = 0
        while at < audio.count {
            pending += audio[at..<min(at + sr, audio.count)]
            at += sr
            while true {
                let frames = LiveTranscriber.frameRMS(pending)
                if !LiveTranscriber.hasSpeech(frames, quiet: quiet) {
                    if pending.count >= 2 * sr { pending.removeAll() }
                    break
                }
                guard let cut = LiveTranscriber.phraseEnd(frames: frames, sampleCount: pending.count, quiet: quiet) else { break }
                let phrase = Array(pending.prefix(cut))
                pending.removeFirst(cut)
                let top = try await vad.process(phrase).map(\.probability).max() ?? 0
                let text = try await backend.transcribeChunk(samples: phrase, languages: [language], translateTo: nil,
                                                             diarize: false, previousContext: nil, speakerHints: [])
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
                let words = clean.split(separator: " ").count
                print(String(format: "PHRASE\t%.3f\t%.1f\t%d\t%@", top, Double(phrase.count) / Double(sr), words, clean))
            }
        }
        return 0
    } catch {
        print("[livecheck] ❌ \(error)")
        return 1
    }
}

/// Speech probability of each file by the VAD: max, share of 256 ms windows over 0.5.
@MainActor
func cmdVad(_ paths: [String]) async -> Int32 {
    do {
        let vad = try await VadManager()
        for path in paths {
            let results = try await vad.process(URL(fileURLWithPath: path))
            let probs = results.map(\.probability)
            let over = probs.filter { $0 > 0.5 }.count
            print(String(format: "%@  max %.2f  over0.5 %d/%d", (path as NSString).lastPathComponent,
                         probs.max() ?? 0, over, probs.count))
        }
        return 0
    } catch {
        print("[vad] ❌ \(error)")
        return 1
    }
}

/// "Ask your meetings" from the command line: plan, ranked sources, answer.
@MainActor
func cmdAsk(_ question: String, includeArchived: Bool = false) async -> Int32 {
    do {
        let service = try KBService.openReadOnly()
        let lines = try service.meetingLines(includeArchived: includeArchived)
        let factory = BackendFactory(prompts: PromptStore(), apiKeys: APIKeyStore())
        let t0 = Date()
        let answer = try await MeetingAsk.ask(question, lines: lines,
                                              me: TranscriptionRunner.meName(UserDefaults.standard.string(forKey: "ui.myName")),
                                              model: OnDeviceMeetingAskModel(factory: factory))
        print(answer.found ? answer.text : "(no answer)")
        for s in answer.cited + answer.nearby {
            print("[\(s.number)] \(s.passage.title) @\(Int(s.passage.start))s")
        }
        print(String(format: "[ask] %.1f s, widened=\(answer.widened)", Date().timeIntervalSince(t0)))
        return 0
    } catch {
        print("[ask] ❌ \(error)")
        return 1
    }
}

/// What Ask would propose for a request such as "add the missing meetings to
/// Blits": the evidence and the list, read-only.
func cmdOrganize(_ request: String) -> Int32 {
    do {
        let service = try KBService.openReadOnly()
        let known = try service.organizeContext()
        guard case .organize(let target) = OrganizeAsk.route(request, folders: known.folders, tags: known.tags) else {
            print("[organize] the request names no folder or tag it could file into. Folders: \(known.folders.map(\.name).joined(separator: ", "))")
            return 1
        }
        let me = TranscriptionRunner.meName(UserDefaults.standard.string(forKey: "ui.myName"))
        let proposal = OrganizeAsk.propose(facts: known.facts, target: target, me: me)
        print("target: \(proposal.target.name) (\(proposal.members) recordings)")
        print("people: \(proposal.people.joined(separator: ", "))")
        print("companies: \(proposal.domains.joined(separator: ", "))")
        for item in proposal.items {
            let why = item.evidence.map { "\($0.kind == .voice ? "voice" : "invite"): \($0.value)" }.joined(separator: "; ")
            print("\(item.strong ? "+" : "?") \(item.date.formatted(date: .abbreviated, time: .omitted)) \(item.title) — \(why)")
        }
        print("[organize] \(proposal.items.filter(\.strong).count) strong, \(proposal.items.filter { !$0.strong }.count) weak, \(proposal.inOtherFolders) more sit in other folders")
        return 0
    } catch {
        print("[organize] ❌ \(error)")
        return 1
    }
}

/// Three concurrent generations at the text model: they must queue, not
/// starve one another (a starved one comes back empty).
@MainActor
func cmdGenTest() async -> Int32 {
    let prompts = PromptStore()
    let factory = BackendFactory(prompts: prompts, apiKeys: APIKeyStore())
    let backend = factory.backend(for: .localText)
    do {
        print("[gentest] loading \(ModelCatalog.selected(.general).name)…")
        try await backend.load(modelPath: nil)
        let t0 = Date()
        async let a = backend.generateText(
            systemInstruction: "You answer in exactly one word.",
            userMessage: "Name any color.", maxTokens: 8)
        async let b = backend.generateText(
            systemInstruction: "You answer in exactly one word.",
            userMessage: "Name any animal.", maxTokens: 8)
        async let c = backend.generateText(
            systemInstruction: "You answer in exactly one word.",
            userMessage: "Name any city.", maxTokens: 8)
        let (ra, rb, rc) = try await (a, b, c)
        let dt = Date().timeIntervalSince(t0)
        print("[gentest] concurrent results in \(String(format: "%.1f", dt))s:")
        print("  A: \(ra.prefix(40))  (\(ra.count) chars)")
        print("  B: \(rb.prefix(40))  (\(rb.count) chars)")
        print("  C: \(rc.prefix(40))  (\(rc.count) chars)")
        let empties = [ra, rb, rc].filter(\.isEmpty).count
        print(empties == 0 ? "[gentest] ✓ PASS — no starved generations" : "[gentest] ❌ FAIL — \(empties) empty")
        return empties == 0 ? 0 : 1
    } catch {
        print("[gentest] ❌ \(error)")
        return 1
    }
}

/// Edit by voice on a selection with the local text model: the same prompt,
/// tidy-up and guard the app uses. `text` is the selection, or @path.
/// Exit 0 when the edit would be pasted, 1 when the app would refuse it.
func cmdDictEdit(instruction: String, text: String) async -> Int32 {
    var selection = text
    if text.hasPrefix("@") {
        guard let read = try? String(contentsOfFile: String(text.dropFirst()), encoding: .utf8) else {
            print("[dictedit] cannot read \(text.dropFirst())"); return 66
        }
        selection = read
    }
    guard SelectionEdit.fits(selection) else {
        print("[dictedit] the selection must be 1–\(SelectionEdit.maxSelectionCharacters) characters"); return 64
    }
    let backend = BackendFactory(prompts: PromptStore(), apiKeys: APIKeyStore()).backend(for: .localText)
    do {
        print("[dictedit] loading \(ModelCatalog.selected(.general).name)…")
        try await backend.load(modelPath: nil)
        let t0 = Date()
        let out = try await backend.generateText(
            systemInstruction: SelectionEdit.systemPrompt,
            userMessage: SelectionEdit.userPrompt(selection: selection, instruction: instruction),
            maxTokens: SelectionEdit.maxTokens(forSelection: selection))
        let edited = SelectionEdit.tidy(out, selection: selection)
        let verdict = SelectionEdit.judge(selection: selection, instruction: instruction, edited: edited)
        print("== \(String(format: "%.1f", Date().timeIntervalSince(t0)))s · \(selection.count) → \(edited.count) chars · \(verdict)")
        print(SelectionEdit.preservingEdges(of: selection, edited))
        return verdict == .accept ? 0 : 1
    } catch {
        print("[dictedit] ❌ \(error)")
        return 1
    }
}

/// Dictation styles on a draft with the local text model: the same prompt
/// and guard the app uses. `style` is message, letter, bullets or all;
/// `text` is the draft, or @path to read it from a file.
func cmdDictStyle(style: String, text: String) async -> Int32 {
    let styles: [DictationStyle] = style == "all"
        ? DictationStyle.allCases.filter { $0 != .off }
        : [DictationStyle(rawValue: style)].compactMap { $0 }
    guard !styles.isEmpty, !styles.contains(.off) else {
        print("[dictstyle] style must be message, letter, bullets or all"); return 64
    }
    var draft = text
    if text.hasPrefix("@") {
        guard let read = try? String(contentsOfFile: String(text.dropFirst()), encoding: .utf8) else {
            print("[dictstyle] cannot read \(text.dropFirst())"); return 66
        }
        draft = read.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let backend = BackendFactory(prompts: PromptStore(), apiKeys: APIKeyStore()).backend(for: .localText)
    do {
        print("[dictstyle] loading \(ModelCatalog.selected(.general).name)…")
        try await backend.load(modelPath: nil)
        var rejected = 0
        for st in styles {
            let t0 = Date()
            let out = try await backend.generateText(
                systemInstruction: st.systemPrompt,
                userMessage: st.userPrompt(draft: draft),
                maxTokens: st.maxTokens(forDraft: draft))
            var tidy = DictationStyle.tidy(out, draft: draft)
            let ok = DictationStyle.accept(draft: draft, rewrite: tidy)
            // The app signs with Settings › My name; the CLI reads the same value.
            if ok, st == .letter {
                tidy = DictationStyle.signed(tidy, name: UserDefaults(suiteName: "nl.ihnatov.Transcriberr")?.string(forKey: "ui.myName"))
            }
            if !ok { rejected += 1 }
            print("\n== \(st.rawValue) · \(String(format: "%.1f", Date().timeIntervalSince(t0)))s · \(draft.count) → \(tidy.count) chars · \(ok ? "accepted" : "REJECTED")")
            print(tidy)
        }
        return rejected == 0 ? 0 : 1
    } catch {
        print("[dictstyle] ❌ \(error)")
        return 1
    }
}

/// Meeting brief on a real transcript (.txt) with the local text model — shows
/// what the model proposes, what the guards accept, and how long one
/// whole-transcript read takes.
@MainActor
func cmdBrief(path: String) async -> Int32 {
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    guard let text = try? String(contentsOf: url, encoding: .utf8) else {
        print("[brief] ❌ cannot read \(path)"); return 1
    }
    let app = UserDefaults(suiteName: "nl.ihnatov.Transcriberr")
    let vocabulary = app?.string(forKey: "prompt.vocabulary") ?? ""
    let factory = BackendFactory(prompts: PromptStore(), apiKeys: APIKeyStore())
    let backend = factory.backend(for: .localText)
    do {
        try await backend.load(modelPath: nil)
        let parts = MeetingBriefBuilder.sections(text)
        print("[brief] \(text.count) chars ≈ \(MeetingBriefBuilder.estimatedTokens(text)) tokens → \(parts.count) section(s)")
        let t0 = Date()
        let brief = try await MeetingBriefBuilder.build(transcript: text, vocabulary: vocabulary) { system, user, maxTokens in
            let raw = try await backend.generateText(systemInstruction: system, userMessage: user, maxTokens: maxTokens)
            print("── raw model output ──\n\(raw)\n──────────────────────")
            return raw
        }
        print("[brief] ✓ \(String(format: "%.0f", Date().timeIntervalSince(t0)))s")
        print(brief.promptBlock)
        for f in brief.fixes {
            print("ACCEPTED FIX  \(f.from) → \(f.to)  (\(MeetingBriefBuilder.occurrences(of: f.from, in: text))×)")
        }
        return 0
    } catch {
        print("[brief] ❌ \(error)"); return 1
    }
}

/// Full transcription pipeline, headless — same code path as the app's
/// RUN button, for validating changes on real recordings without a deploy.
@MainActor
func cmdRun(path: String, speakers: Int, backend: String = "parakeet-v3",
            engineA: String? = nil, engineB: String? = nil,
            language: String = "English") async -> Int32 {
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    guard let kind = BackendFactory.Kind(rawValue: backend) else {
        print("unknown backend '\(backend)' — one of \(BackendFactory.Kind.allCases.map(\.rawValue))")
        return 64
    }
    if kind == .ensemble {
        UserDefaults.standard.set(engineA ?? "whisper-large-v3", forKey: "ensemble.engineA")
        UserDefaults.standard.set(engineB ?? "parakeet-v3", forKey: "ensemble.engineB")
        UserDefaults.standard.set(true, forKey: "ui.superMaxQuality")
        // A/B switch for scripts/eval-set.sh: TRANSCRIBERR_LONGFORM=1/0
        // forces long-form Whisper on/off; unset = the language default.
        switch ProcessInfo.processInfo.environment["TRANSCRIBERR_LONGFORM"] {
        case "1": UserDefaults.standard.set(true, forKey: "ensemble.whisperLongForm")
        case "0": UserDefaults.standard.set(false, forKey: "ensemble.whisperLongForm")
        default: UserDefaults.standard.removeObject(forKey: "ensemble.whisperLongForm")
        }
    }
    // The CLI has its own defaults domain; borrow the app's vocabulary so a
    // headless run biases and votes exactly as the app would.
    // TRANSCRIBERR_NO_VOCAB=1: run as a user with no vocabulary at all (to
    // measure what a meeting context alone brings).
    if ProcessInfo.processInfo.environment["TRANSCRIBERR_NO_VOCAB"] == "1" {
        for key in ["prompt.vocabulary", "prompt.vocabulary.byLang", DisputeLearning.key] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    } else if let app = UserDefaults(suiteName: "nl.ihnatov.Transcriberr") {
        for key in ["prompt.vocabulary", "prompt.vocabulary.byLang"] {
            if let v = app.string(forKey: key) { UserDefaults.standard.set(v, forKey: key) }
        }
        if let learned = app.stringArray(forKey: DisputeLearning.key) {
            UserDefaults.standard.set(learned, forKey: DisputeLearning.key)
        }
    }
    let prompts = PromptStore()
    let factory = BackendFactory(prompts: prompts, apiKeys: APIKeyStore())
    // The whole process is one job: as in the app while a job runs, the text
    // model's idle release must not fire. After 3 quiet minutes it would take
    // Super's engines with it ("Ensemble backend not loaded").
    factory.textReleaseAllowed = { false }
    let runner = TranscriptionRunner(factory: factory, prompts: prompts, diarization: DiarizationRunner())
    var params = TranscriptionRunner.Params(
        file: url, backend: kind, modelDirectory: nil,
        languages: language == "auto" ? [] : Set(language.split(separator: ",").map(String.init)), translateTo: nil,
        diarize: true, hybridDiarize: false, expectedSpeakers: speakers)
    // A/B for meeting context: TRANSCRIBERR_CONTEXT=<MeetingContext.json>
    // (as `transcriberrcli context` prints it) runs with that invite.
    if let path = ProcessInfo.processInfo.environment["TRANSCRIBERR_CONTEXT"],
       let json = try? String(contentsOfFile: path, encoding: .utf8) {
        params.meetingContext = MeetingContext.decode(json)
        if let mc = params.meetingContext, mc.voteTerms == nil {
            params.meetingContext?.voteTerms = MeetingContext.voteTerms(from: mc.calendarTerms)
        }
        FileHandle.standardError.write("meeting context: \(params.meetingContext?.allTerms ?? [])\n".data(using: .utf8)!)
    }
    let t0 = Date()
    var disputes: [WordDispute] = []
    do {
        for try await ev in runner.run(params) {
            switch ev {
            case .stage(let text, let f):
                FileHandle.standardError.write("[\(Int(f * 100))%] \(text)\n".data(using: .utf8)!)
            case .segments(_, let segs) where ProcessInfo.processInfo.environment["TRANSCRIBERR_SHOW_LIVE"] == "1":
                for s in segs {
                    FileHandle.standardError.write("LIVE \(String(format: "%.1f", s.startSeconds))\t\(s.speakerKey ?? "?")\t\(s.text)\n".data(using: .utf8)!)
                }
            case .disputes(let d):
                disputes = d
            case .done(let segs):
                print("### DONE \(String(format: "%.0f", Date().timeIntervalSince(t0)))s \(segs.count) segments")
                // On stderr: stdout is the transcript eval-set.sh scores.
                let shown = DisputeIndex.locate(d: disputes, in: segs.map { ($0.startSeconds, $0.endSeconds, $0.text) })
                var report = "### DISPUTES \(disputes.count) found, \(shown.count) shown in the final text\n"
                for (seg, hit) in shown {
                    report += "DISPUTE \(String(format: "%.1f", segs[seg].startSeconds))\t\(hit.dispute.chosen) | \(hit.dispute.alternative)\n"
                }
                FileHandle.standardError.write(report.data(using: .utf8)!)
                for s in segs {
                    let k = s.speakerName ?? s.speakerKey ?? "?"
                    print("\(String(format: "%.1f", s.startSeconds))\t\(k)\t\(s.text)\t\(s.speakerKey ?? "")")
                }
            default: break
            }
        }
        return 0
    } catch {
        print("### FAILED \(error)")
        return 1
    }
}

/// Prints the meeting context a recording made at `start` (ISO 8601, local
/// "yyyy-MM-dd HH:mm", or a recording file whose creation date is used)
/// would get: the invite, its terms, and the past events with its people.
@MainActor
func cmdContext(start: String, minutes: Double) async -> Int32 {
    var date: Date?
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
    date = ISO8601DateFormatter().date(from: start) ?? f.date(from: start)
    // A meeting file: its name says when it started.
    if date == nil, let iv = MeetingContext.recordedInterval(audioPath: start, createdAtMillis: 0, duration: minutes * 60) {
        date = iv.start
    }
    guard let date else { print("cannot read a date from '\(start)'"); return 64 }
    guard let mc = await MeetingContext.lookup(start: date, end: date.addingTimeInterval(minutes * 60), ask: true) else {
        print("no invite covers \(date) (+\(Int(minutes)) min) — or calendar access was refused")
        return 1
    }
    let past = MeetingContext.pastEvents(sharing: mc)
    FileHandle.standardError.write("""
        title: \(mc.title)
        attendees: \(mc.attendees)
        invite terms: \(mc.inviteTerms)
        calendar terms: \(mc.calendarTerms)
        past events with these people: \(past.count)\n
        """.data(using: .utf8)!)
    print(MeetingContext.encode(mc) ?? "")
    return 0
}

/// `bench`: per language, how much checked speech the user's corrections
/// built and the engine-vs-user WER of the text they corrected.
/// `bench score <backend> [engA engB]`: runs that engine on every clip and
/// scores it against the references, per language.
@MainActor
func cmdBench(_ argv: [String]) async -> Int32 {
    var argv = argv
    var dir = Benchmark.root
    if let i = argv.firstIndex(of: "--dir"), i + 1 < argv.count {
        dir = URL(fileURLWithPath: NSString(string: argv[i + 1]).expandingTildeInPath)
        argv.removeSubrange(i...(i + 1))
    }
    let items = Benchmark.items(in: dir)
    print("\(items.count) checked lines in \(dir.path)")
    for s in Benchmark.summary(items) {
        print(String(format: "  %-10@ %3d lines %6.1f min %5d words  first engine text vs you: %5.1f%% WER",
                     s.language as NSString, s.items, s.seconds / 60, s.words, s.wer * 100))
    }
    guard argv.first == "score", argv.count >= 2, let kind = BackendFactory.Kind(rawValue: argv[1]) else { return 0 }
    // Score as the app runs: with the user's vocabulary and word choices.
    if let app = UserDefaults(suiteName: "nl.ihnatov.Transcriberr") {
        for key in ["prompt.vocabulary", "prompt.vocabulary.byLang"] {
            if let v = app.string(forKey: key) { UserDefaults.standard.set(v, forKey: key) }
        }
        if let learned = app.stringArray(forKey: DisputeLearning.key) {
            UserDefaults.standard.set(learned, forKey: DisputeLearning.key)
        }
    }
    if kind == .ensemble {
        UserDefaults.standard.set(argv.count > 2 ? argv[2] : "whisper-large-v3", forKey: "ensemble.engineA")
        UserDefaults.standard.set(argv.count > 3 ? argv[3] : "parakeet-v3", forKey: "ensemble.engineB")
        UserDefaults.standard.set(true, forKey: "ui.superMaxQuality")
    }
    let prompts = PromptStore()
    let factory = BackendFactory(prompts: prompts, apiKeys: APIKeyStore())
    let runner = TranscriptionRunner(factory: factory, prompts: prompts, diarization: DiarizationRunner())
    var totals: [String: (errors: Int, words: Int)] = [:]
    for (k, it) in items.enumerated() {
        let params = TranscriptionRunner.Params(
            file: dir.appendingPathComponent(it.clip), backend: kind,
            languages: it.language.map { [$0] } ?? [])
        var hyp = ""
        do {
            for try await ev in runner.run(params) {
                if case .done(let segs) = ev {
                    hyp = segs.filter { Benchmark.onSide(speakerKey: $0.speakerKey, track: it.track) }
                        .map(\.text).joined(separator: " ")
                }
            }
        } catch {
            FileHandle.standardError.write("item \(k + 1) failed: \(error)\n".data(using: .utf8)!)
        }
        let e = Benchmark.wordErrors(ref: it.reference, hyp: hyp)
        let lang = it.language ?? "Unknown"
        totals[lang] = ((totals[lang]?.errors ?? 0) + e.errors, (totals[lang]?.words ?? 0) + e.words)
        print("ITEM \(k + 1)/\(items.count)\t\(lang)\t\(e.errors)/\(e.words)\t\(hyp.prefix(80))")
    }
    for (lang, t) in totals.sorted(by: { $0.key < $1.key }) {
        print(String(format: "### %@ %@: %.1f%% WER (%d words)", kind.rawValue, lang,
                     t.words == 0 ? 0 : Double(t.errors) / Double(t.words) * 100, t.words))
    }
    return 0
}

/// Replays finalize on inputs a run saved with TRANSCRIBERR_DUMP_FINALIZE.
@MainActor
func cmdRefinalize(path: String) -> Int32 {
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    guard let data = try? Data(contentsOf: url),
          let dump = try? JSONDecoder().decode(FinalizeDump.self, from: data) else {
        print("cannot read finalize dump at \(url.path)"); return 1
    }
    let prompts = PromptStore()
    let runner = TranscriptionRunner(
        factory: BackendFactory(prompts: prompts, apiKeys: APIKeyStore()),
        prompts: prompts, diarization: DiarizationRunner())
    let voice = ProcessInfo.processInfo.environment["TRANSCRIBERR_NO_VOICE"] == "1" ? nil : dump.voice
    let out = runner.finalizeSegments(
        dump.rawSegments, diarize: dump.diarize, splitTracks: dump.splitTracks,
        expectedSpeakers: dump.expectedSpeakers, diarSegments: dump.diarSegments,
        myName: dump.myName,
        timelines: ProcessInfo.processInfo.environment["TRANSCRIBERR_NO_TIMING"] == "1" ? [:] : dump.timedTimelines,
        // A/B: TRANSCRIBERR_NO_VOICE=1 replays with the loudness timeline instead.
        micSpeech: voice == nil ? dump.micSpeechRanges : nil,
        voice: voice,
        micEcho: dump.micEcho ?? false,
        clusterVoice: ProcessInfo.processInfo.environment["TRANSCRIBERR_NO_VOICE"] == "1" ? nil : dump.clusterVoice,
        sysSound: dump.sysSoundRanges)
    for s in out {
        print(String(format: "%.1f\t%.1f\t", s.startSeconds, s.endSeconds) + "\(s.speakerKey ?? "?")\t\(s.text)")
    }
    return 0
}

/// Whisper language detection over sliding windows of a file (experiment:
/// can it find the English stretches inside a Ukrainian meeting?).
@MainActor
func cmdLangID(path: String, window: Double) async -> Int32 {
    // A zero window never advances (infinite loop); a negative one traps on
    // an inverted slice range.
    guard window > 0 else { print("window must be > 0 seconds"); return 64 }
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    guard let samples = try? await AudioDecoder().decodeAll(file: url) else { print("decode failed"); return 1 }
    do {
        let pipe = try await WhisperKit(WhisperKitConfig(model: "large-v3", verbose: false, prewarm: true))
        if pipe.modelState != .loaded { try await pipe.loadModels() }
        let hop = window / 2
        var t = 0.0
        while t + window <= Double(samples.count) / 16_000 {
            let a = Int(t * 16_000), b = Int((t + window) * 16_000)
            let slice = Array(samples[a..<b])
            if (WhisperBackend.peakWindowRMS(slice) ?? 0) >= 0.01 {
                guard let tokenizer = pipe.tokenizer else { print("no tokenizer"); return 1 }
                let r = try await WhisperLanguageProbe.detect(pipe: pipe, tokenizer: tokenizer, samples: slice)
                let top = r.probs.sorted { $0.value > $1.value }.prefix(3)
                    .map { "\($0.key) \(String(format: "%.2f", $0.value))" }.joined(separator: ", ")
                let pair = WhisperBackend.pickAllowed(["ar", "en"], probs: r.probs)
                print(String(format: "%6.1f  %@  [%@]  en+ar → %@", t, r.top, top, pair))
            }
            t += hop
        }
        return 0
    } catch { print("\(error)"); return 1 }
}

/// Dry run of `TranscriptHygiene.applyVocabulary` over a text file, line by
/// line, with the app's vocabulary — every changed line is printed.
@MainActor
func cmdVocab(path: String, language: String) -> Int32 {
    let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { print("cannot read \(path)"); return 1 }
    if let app = UserDefaults(suiteName: "nl.ihnatov.Transcriberr") {
        for key in ["prompt.vocabulary", "prompt.vocabulary.byLang"] {
            if let v = app.string(forKey: key) { UserDefaults.standard.set(v, forKey: key) }
        }
    }
    let terms = TranscriptHygiene.vocabularyTerms(languages: [language])
    var changed = 0
    for line in text.components(separatedBy: "\n") {
        let fixed = TranscriptHygiene.applyVocabulary(line, terms: terms)
        if fixed != line { changed += 1; print("- \(line)\n+ \(fixed)") }
    }
    print("### \(changed) lines changed, \(terms.count) terms")
    return 0
}

/// Offline echo-cancellation check over a meeting's track pair.
@MainActor
func cmdAEC(base: String) async -> Int32 {

    let baseURL = URL(fileURLWithPath: NSString(string: base).expandingTildeInPath)
    guard let mic = AudioCompressor.sidecarURL(for: baseURL, kind: "mic"),
          let sys = AudioCompressor.sidecarURL(for: baseURL, kind: "sys") else {
        print("[aec] ❌ no mic/sys sidecar found next to \(baseURL.lastPathComponent) (checked .m4a and .wav)")
        return 1
    }
    let decoder = AudioDecoder()
    do {
        let m = try await decoder.decodeAll(file: mic)
        let r = try await decoder.decodeAll(file: sys)
        print("[aec] mic \(m.count) smp, sys \(r.count) smp — running NLMS…")
        let t0 = Date()
        let (cleaned, outcome, echoDelay, _) = try await EchoCanceller.cancelGuided(mic: m, ref: r, print: VoiceprintStore.load())
        var ein = 0.0, eout = 0.0
        for v in m { ein += Double(v * v) }
        for v in cleaned { eout += Double(v * v) }
        let erle = 10 * log10(ein / max(eout, 1e-12))
        // write cleaned wav for offline analysis
        if let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
           let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(cleaned.count)) {
            buf.frameLength = AVAudioFrameCount(cleaned.count)
            cleaned.withUnsafeBufferPointer { src in buf.floatChannelData![0].update(from: src.baseAddress!, count: cleaned.count) }
            let outURL = baseURL.deletingPathExtension().appendingPathExtension("aec.wav")
            if let f = try? AVAudioFile(forWriting: outURL, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false) {
                try? f.write(from: buf)
                print("[aec] cleaned → \(outURL.lastPathComponent)")
            }
        }
        print("[aec] ✓ \(String(format: "%.1f", Date().timeIntervalSince(t0)))s — mic energy reduced by \(String(format: "%.1f", erle)) dB (echo removed; user speech preserved)")
        // The file the app would play back, written beside the cleaned
        // track; the recording itself is not touched.
        let mix = MeetingMixRebuilder.playbackMix(cleanedMic: cleaned, outcome: outcome, echoDelay: echoDelay, sys: r)
        if let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
           let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(mix.count)) {
            buf.frameLength = AVAudioFrameCount(mix.count)
            mix.withUnsafeBufferPointer { src in buf.floatChannelData![0].update(from: src.baseAddress!, count: mix.count) }
            let outURL = baseURL.deletingPathExtension().appendingPathExtension("mix.wav")
            if let f = try? AVAudioFile(forWriting: outURL, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false) {
                try? f.write(from: buf)
                print("[aec] playback mix → \(outURL.lastPathComponent)")
            }
        }
        return 0
    } catch {
        print("[aec] ❌ \(error)")
        return 1
    }
}

@MainActor
func main() async -> Int32 {
    switch command {
    case "record":
        let s = (args.count > 2 ? Double(args[2]) : nil) ?? 5
        return await cmdRecord(seconds: s)
    case "meetingmove":
        let s = (args.count > 2 ? Double(args[2]) : nil) ?? 12
        return await cmdMeetingMove(seconds: s)
    case "decode":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdDecode(path: args[2])
    case "noisesup":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdNoiseSup(path: args[2])
    case "transcribe":
        guard args.count > 2 else { usage(); return 64 }
        let rest = Array(args.dropFirst(2))
        var path: String?, json = false, language: String?
        var i = 0
        while i < rest.count {
            switch rest[i] {
            case "--json": json = true
            case "--language" where i + 1 < rest.count: i += 1; language = rest[i]
            default: if path == nil { path = rest[i] } else { usage(); return 64 }
            }
            i += 1
        }
        guard let path else { usage(); return 64 }
        return await cmdTranscribe(path: path, json: json, language: language)
    case "diarize":
        guard args.count > 3 else { usage(); return 64 }
        return await cmdDiarize(list: args[2], outDir: args[3], speakers: args.count > 4 ? Int(args[4]) ?? 0 : 0)
    case "superdiar":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdSuperDiar(path: args[2])
    case "whisperbench":
        guard args.count > 4 else { usage(); return 64 }
        return await cmdWhisperBench(placement: args[2], language: args[3], paths: Array(args[4...]))
    case "whisper":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdWhisper(path: args[2], language: args.count > 3 ? args[3] : nil)
    case "livecheck":
        guard args.count > 4 else { usage(); return 64 }
        return await cmdLiveCheck(path: args[2], language: args[3], gainDB: Float(args[4]) ?? 0,
                                  quiet: args.count <= 5 || args[5] != "old")
    case "vad":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdVad(Array(args.dropFirst(2)))
    case "gentest":
        return await cmdGenTest()
    case "dictedit":
        guard args.count > 3 else { usage(); return 64 }
        return await cmdDictEdit(instruction: args[2], text: Array(args.dropFirst(3)).joined(separator: " "))
    case "dictstyle":
        guard args.count > 3 else { usage(); return 64 }
        return await cmdDictStyle(style: args[2], text: Array(args.dropFirst(3)).joined(separator: " "))
    case "ask":
        let rest = Array(args.dropFirst(2))
        let words = rest.filter { $0 != "--include-archive" }
        guard !words.isEmpty else { usage(); return 64 }
        return await cmdAsk(words.joined(separator: " "), includeArchived: rest.contains("--include-archive"))
    case "organize":
        let words = Array(args.dropFirst(2))
        guard !words.isEmpty else { usage(); return 64 }
        return cmdOrganize(words.joined(separator: " "))
    case "textbench":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdTextBench(calls: args[2], modelID: args.count > 3 ? args[3] : nil)
    case "models":
        return await cmdModels(Array(args.dropFirst(2)))
    case "refinalize":
        guard args.count > 2 else { usage(); return 64 }
        return cmdRefinalize(path: args[2])
    case "run":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdRun(
            path: args[2],
            speakers: args.count > 3 ? Int(args[3]) ?? 0 : 0,
            backend: args.count > 4 ? args[4] : "parakeet-v3",
            engineA: args.count > 5 ? args[5] : nil,
            engineB: args.count > 6 ? args[6] : nil,
            language: args.count > 7 ? args[7] : "English")
    case "bench":
        return await cmdBench(Array(args.dropFirst(2)))
    case "context":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdContext(start: args[2], minutes: args.count > 3 ? Double(args[3]) ?? 30 : 30)
    case "langid":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdLangID(path: args[2], window: args.count > 3 ? Double(args[3]) ?? 4 : 4)
    case "vocab":
        guard args.count > 2 else { usage(); return 64 }
        return cmdVocab(path: args[2], language: args.count > 3 ? args[3] : "English")
    case "brief":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdBrief(path: args[2])
    case "aec":
        guard args.count > 2 else { usage(); return 64 }
        return await cmdAEC(base: args[2])
    case "kb":
        return cmdKB(Array(args.dropFirst(2)))
    case "restore-backups":
        return cmdRestoreBackups(dryRun: args.dropFirst(2).contains("--dry-run"))
    case "migrate-audio":
        return await cmdMigrateAudio(dryRun: args.dropFirst(2).contains("--dry-run"))
    case "migrate-echo":
        return await cmdMigrateEcho(dryRun: args.dropFirst(2).contains("--dry-run"))
    case "mcp":
        return runMCPServer()
    case "voice":
        return await cmdVoice(Array(args.dropFirst(2)))
    case "virtualmic":
        return await cmdVirtualMic(Array(args.dropFirst(2)))
    case "whisperloop":
        return await cmdWhisperLoop(Array(args.dropFirst(2)))
    case "uk-model":
        return await cmdUKModel(args.count > 2 ? args[2] : "status")
    case "help", "-h", "--help":
        usage()
        return 0
    default:
        usage()
        return 64
    }
}

/// Parakeet UK release on this Mac and on Hugging Face. `update` fetches a
/// newer release and switches to it at once, unless the app is running.
func cmdUKModel(_ sub: String) async -> Int32 {
    guard sub == "status" || sub == "update" else {
        FileHandle.standardError.write(Data("usage: transcriberrcli uk-model [status|update]\n".utf8))
        return 64
    }
    let installed = ParakeetUKModel.manifest(at: ParakeetUKModel.modelDirectory)
    print("installed: \(ParakeetUKModel.isInstalled() ? ParakeetUKModel.versionName() : "none")"
          + " @ \(installed.map { String($0.revision.prefix(8)) } ?? "no manifest (4.7.0 install)")")
    if let pending = ParakeetUKModel.manifest(at: ParakeetUKModel.pendingDirectory) {
        print("waiting for the next launch: \(ParakeetUKModel.versionName(at: ParakeetUKModel.pendingDirectory)) @ \(pending.revision.prefix(8))")
    }
    do {
        let latest = try await ParakeetUKModel.fetchLatest()
        print("on Hugging Face: \(latest.revision.prefix(8)), \(latest.files.count) files, \(latest.totalBytes / 1_000_000) MB")
    } catch {
        print("Hugging Face: \(error.localizedDescription)"); return 1
    }
    guard sub == "update" else { return 0 }
    let result = await ParakeetUKModel.checkForUpdate()
    print("update check: \(result)")
    // The running app may have the current files open: it switches at its
    // next launch instead.
    if NSRunningApplication.runningApplications(withBundleIdentifier: "nl.ihnatov.Transcriberr").isEmpty {
        ParakeetUKModel.applyPendingUpdate()
    } else {
        print("Transcriberr is running: the new release takes over at its next launch")
    }
    let now = ParakeetUKModel.manifest(at: ParakeetUKModel.modelDirectory)
    print("now: \(ParakeetUKModel.versionName()) @ \(now.map { String($0.revision.prefix(8)) } ?? "no manifest")")
    if case .failed = result { return 1 }
    return 0
}

let exitCode = await main()
// Backup writes are queued off-thread; exit() would drop any still pending.
BackupService.flush()
exit(exitCode)

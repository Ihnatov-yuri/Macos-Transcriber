import Foundation
import AVFoundation

/// Transcodes a finished recording from WAV to AAC (.m4a) to reclaim disk
/// space — 16 kHz mono AAC at 48 kbps is roughly a tenth the size of the
/// equivalent Float32 WAV, and every reader in the app (AudioDecoder,
/// WaveformLoader, AVPlayer playback) already accepts any AVFoundation-
/// supported format, so nothing downstream needs to change.
///
/// The live recorders (WavRecorder, MeetingRecorder) and RecordingRepository
/// merge() write WAV: real-time encoder work
/// inside a CoreAudio IO callback is not a risk worth taking with live
/// capture, and merge()'s alignment/concatenation math is proven and
/// shouldn't be touched to save disk space. This runs AFTER a WAV is fully
/// written and closed, and after the Recording row referencing it is
/// already saved, as a separate, independently-verified step.
nonisolated enum AudioCompressor {
    private static let aacBitrate = 48_000
    /// Sidecar kinds MeetingRecorder/merge() ever produce alongside a main
    /// mix — the single source of truth other code should read from
    /// instead of repeating the literal list.
    static let sidecarKinds = ["mic", "sys"]

    enum CompressError: LocalizedError {
        case durationMismatch(original: Double, transcoded: Double)
        case invalidDuration
        case noAudioTrack

        var errorDescription: String? {
            switch self {
            case .durationMismatch(let o, let t):
                return "Transcoded duration (\(t)s) doesn't match original (\(o)s)."
            case .invalidDuration:
                return "Could not determine a valid duration — refusing to verify a transcode blind."
            case .noAudioTrack:
                return "No audio track to transcode."
            }
        }
    }

    /// Compresses a recording's main file and, when requested, its known
    /// sidecar kinds — concurrently (independent files, no reason to
    /// serialize) and logged on failure. Never throws: a compression
    /// failure must never cost the recording itself, so every file falls
    /// back to its original WAV URL on error. Returns the main file's
    /// final URL.
    ///
    /// The main file is transcoded and verified alongside the sidecars, but
    /// its WAV is deleted only once they are done, right before returning.
    /// Deleting it the moment its own transcode finished would leave the
    /// caller's row pointing at a missing WAV for as long as the sidecars
    /// still took, and a crash in that stretch would strand the row. This
    /// way the gap is just delete → return → the caller's repoint.
    static func compressRecordingFiles(mainURL: URL, includeSidecars: Bool) async -> URL {
        // Only a WAV main: given its own .m4a, the commit below would delete
        // the file it had just written.
        guard mainURL.pathExtension.lowercased() == "wav" else { return mainURL }
        async let main = transcodeVerifiedOrLog(mainURL, label: "main file")
        if includeSidecars {
            await withTaskGroup(of: Void.self) { group in
                for kind in sidecarKinds {
                    let sidecar = mainURL.deletingPathExtension().appendingPathExtension("\(kind).wav")
                    guard FileManager.default.fileExists(atPath: sidecar.path) else { continue }
                    group.addTask { _ = await compressOrLog(sidecar, label: "\(kind) sidecar") }
                }
            }
        }
        guard let m4a = await main else { return mainURL }
        do {
            try replace(mainURL, with: m4a)
            return m4a
        } catch {
            AppLog.warn("compressor", "main file compression failed for \(mainURL.lastPathComponent): \(error.localizedDescription)")
            return mainURL
        }
    }

    private static func compressOrLog(_ wav: URL, label: String) async -> URL {
        do {
            return try await compressAndReplace(wav)
        } catch {
            AppLog.warn("compressor", "\(label) compression failed for \(wav.lastPathComponent): \(error.localizedDescription)")
            return wav
        }
    }

    private static func transcodeVerifiedOrLog(_ wav: URL, label: String) async -> URL? {
        do {
            return try await transcodeVerified(wav)
        } catch {
            AppLog.warn("compressor", "\(label) compression failed for \(wav.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    /// Transcodes `wav` to a sibling `.m4a`, verifies the decoded duration
    /// matches within tolerance, deletes `wav` ONLY on success, and returns
    /// the new URL. On any failure the original file is left untouched and
    /// no partial `.m4a` survives — never delete-then-fail, never leave an
    /// orphan behind either.
    static func compressAndReplace(_ wav: URL) async throws -> URL {
        let m4a = try await transcodeVerified(wav)
        try replace(wav, with: m4a)
        return m4a
    }

    /// The transcode-and-verify half of `compressAndReplace`: leaves a
    /// verified `.m4a` next to the untouched `wav`, or throws with no
    /// `.m4a` left behind.
    private static func transcodeVerified(_ wav: URL) async throws -> URL {
        let m4a = wav.deletingPathExtension().appendingPathExtension("m4a")
        // Written under a hidden name and renamed once verified: a quit or
        // crash mid-transcode must not leave a truncated file under the
        // name every reader looks for.
        let partial = partialURL(for: m4a)
        defer { try? FileManager.default.removeItem(at: partial) }
        let originalDuration = try await duration(of: wav)
        try await transcode(from: wav, to: partial)
        let newDuration = try await duration(of: partial)
        // Relative tolerance, not a flat absolute one: a fixed 0.5s window
        // gives essentially no protection on a short clip (a 0.3s clip
        // collapsing to 0.1s passes a flat 0.5s check) while being tighter
        // than necessary on a long one. The 0.15s floor covers normal
        // encoder frame-alignment jitter (AAC's 1024-sample frame size is
        // ~64ms at 16kHz) on very short clips.
        let tolerance = max(0.15, originalDuration * 0.02)
        guard abs(newDuration - originalDuration) < tolerance else {
            throw CompressError.durationMismatch(original: originalDuration, transcoded: newDuration)
        }
        if FileManager.default.fileExists(atPath: m4a.path) {
            try FileManager.default.removeItem(at: m4a)
        }
        try FileManager.default.moveItem(at: partial, to: m4a)
        return m4a
    }

    /// Transcodes a quit cut short. Called at launch, before anything
    /// compresses again.
    static func removeStalePartials(in dir: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names where name.hasPrefix(".partial-") {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
            AppLog.info("compressor", "removed \(name) left by an interrupted compression")
        }
    }

    static func partialURL(for m4a: URL) -> URL {
        m4a.deletingLastPathComponent()
            .appendingPathComponent(".partial-" + m4a.lastPathComponent)
    }

    /// The commit half: delete `wav` now that `m4a` is verified.
    private static func replace(_ wav: URL, with m4a: URL) throws {
        do {
            try FileManager.default.removeItem(at: wav)
        } catch {
            // Couldn't remove the original — don't strand a duplicate on
            // disk (defeats the whole point); revert cleanly to
            // original-only rather than leaving both files around.
            try? FileManager.default.removeItem(at: m4a)
            throw error
        }
    }

    /// Locates a recording's `<base>.<kind>.{wav,m4a}` sidecar. The WAV
    /// first: it is deleted only after its `.m4a` was verified, so while it
    /// is there the compression never finished (older builds wrote straight
    /// to the final name, and a quit left that file truncated).
    static func sidecarURL(for mainURL: URL, kind: String) -> URL? {
        let base = mainURL.deletingPathExtension()
        for ext in ["\(kind).wav", "\(kind).m4a"] {
            let candidate = base.appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private static func duration(of url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let d = try await asset.load(.duration)
        // A failed/invalid duration read must not be treated as "0 seconds
        // matches 0 seconds" by the caller's mismatch check — that would
        // let a completely unverified transcode through as if it passed.
        guard d.isValid, d.seconds.isFinite else { throw CompressError.invalidDuration }
        return d.seconds
    }

    @concurrent
    private static func transcode(from src: URL, to dst: URL) async throws {
        if FileManager.default.fileExists(atPath: dst.path) {
            try FileManager.default.removeItem(at: dst)
        }
        let inFile = try AVAudioFile(forReading: src)
        guard inFile.length > 0 else { throw CompressError.noAudioTrack }
        let inFormat = inFile.processingFormat
        let outSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: inFormat.sampleRate,
            AVNumberOfChannelsKey: inFormat.channelCount,
            AVEncoderBitRateKey: aacBitrate,
        ]
        let outFile = try AVAudioFile(forWriting: dst, settings: outSettings,
                                      commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 32_768) else {
            throw NSError(domain: "AudioCompressor", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Buffer allocation failed."])
        }
        // AVAudioFile.read(into:) does NOT signal EOF by returning a
        // zero-length buffer — calling it again once framePosition has
        // already reached length THROWS ("nilError", empirically
        // reproduced) instead. Must check remaining frames before every
        // read, never rely on the read call itself to report EOF.
        while inFile.framePosition < inFile.length {
            try inFile.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try outFile.write(from: buffer)
        }
    }
}

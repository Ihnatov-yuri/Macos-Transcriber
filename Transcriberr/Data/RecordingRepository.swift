import Foundation
import SwiftData
import AVFoundation

/// Mirror of `data/RecordingRepository.kt`.
/// Speaker-name persistence across re-transcription is preserved via an in-DB
/// snapshot built before `replaceSegments(...)` and a JSON sidecar.
nonisolated final class RecordingRepository: @unchecked Sendable {
    private let context: ModelContext
    /// The store behind this repository, for reads on a context of their
    /// own off the main thread.
    var container: ModelContainer { context.container }
    private let postProcessTracker: AudioPostProcessTracker

    init(context: ModelContext, postProcessTracker: AudioPostProcessTracker = AudioPostProcessTracker()) {
        self.context = context
        self.postProcessTracker = postProcessTracker
    }

    // MARK: - Reads

    func all() throws -> [Recording] {
        let descriptor = FetchDescriptor<Recording>(
            sortBy: [.init(\.createdAtMillis, order: .reverse)]
        )
        return try context.fetch(descriptor)
    }

    func get(id: UUID) throws -> Recording? {
        let descriptor = FetchDescriptor<Recording>(
            predicate: #Predicate { $0.id == id }
        )
        return try context.fetch(descriptor).first
    }

    func search(query: String) throws -> [Recording] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return try all() }
        // SwiftData predicates with cross-relationship `contains` get
        // tricky; for now we do an in-memory filter on title + segments.text.
        let all = try all()
        return all.filter { rec in
            if rec.title.lowercased().contains(q) { return true }
            return rec.segments.contains { $0.text.lowercased().contains(q) }
        }
    }

    // MARK: - Writes

    // MARK: Shared merge()/split() audio helpers

    /// `<base>.<ext>` sibling of `path` — e.g. the `.mic.wav` or `.me.json`
    /// sidecar path for a recording's main audio file.
    /// A half's audio and what was written beside it.
    static func removeSplitFiles(main: URL) {
        let fm = FileManager.default
        let stem = main.deletingPathExtension()
        for url in [main, stem.appendingPathExtension("mic.wav"), stem.appendingPathExtension("sys.wav"),
                    stem.appendingPathExtension("me.json")] {
            try? fm.removeItem(at: url)
        }
    }

    /// Runs `work` away from the main actor. Merge and split copy, fade and
    /// write whole recordings (about 115 MB an hour per track): done on the
    /// main actor that froze the window for seconds while the sheet said
    /// "Splitting…".
    @concurrent
    private func offMain<T: Sendable>(_ work: @Sendable () throws -> T) async rethrows -> T {
        try work()
    }

    /// For the tests: told, at each whole-file write, whether it runs on the
    /// main thread. Nil in the app.
    nonisolated(unsafe) static var audioWriteProbe: (@Sendable (Bool) -> Void)?

    private static func monoFormat() throws -> AVAudioFormat {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioDecoder.sampleRate,
                                      channels: 1, interleaved: false) else {
            throw NSError(domain: "Audio", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Audio format setup failed.")])
        }
        return fmt
    }

    private func sidecarPath(_ path: String, _ ext: String) -> URL {
        URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension(ext)
    }

    /// Pad with silence or truncate `samples` to exactly `count` — sidecar
    /// tracks are independently recorded streams and can drift a handful of
    /// samples from the mix they're meant to align with.
    private func aligned(_ samples: [Float], to count: Int) -> [Float] {
        if samples.count == count { return samples }
        if samples.count > count { return Array(samples.prefix(count)) }
        return samples + [Float](repeating: 0, count: count - samples.count)
    }

    /// Concatenates `parts` (in order) into a fresh mono WAV at `target`.
    /// The AVAudioFile writer is GUARANTEED closed — by definite function-
    /// return, not by hoping ARC releases a local at its last use — before
    /// anything downstream (AudioCompressor, a caller re-reading the file)
    /// tries to read it back. AVAudioFile only finalizes a WAV's header (the
    /// data-chunk size) when the writer deallocates; reading it any earlier
    /// sees a truncated/zero-length file. Empirically reproduced: reading
    /// immediately after write(), with the writer still in scope, reports
    /// length 0 until the writer is released.
    private func writeWav(_ parts: [ArraySlice<Float>], to target: URL, format fmt: AVAudioFormat) throws {
        Self.audioWriteProbe?(Thread.isMainThread)
        let f = try AVAudioFile(forWriting: target, settings: fmt.settings,
                                commonFormat: .pcmFormatFloat32, interleaved: false)
        for part in parts where !part.isEmpty {
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt,
                                             frameCapacity: AVAudioFrameCount(part.count)) else { continue }
            buf.frameLength = AVAudioFrameCount(part.count)
            part.withUnsafeBufferPointer { src in
                buf.floatChannelData![0].update(from: src.baseAddress!, count: part.count)
            }
            try f.write(from: buf)
        }
    }

    /// Extracts `[startSeconds, endSeconds)` from `source` into a fresh file
    /// and atomically swaps it in for whatever is currently at `replacing`
    /// — WITHOUT decoding or re-encoding, a bitstream-level trim (`.passthrough`
    /// export). Only usable when `source` is itself already AAC-compressed;
    /// see the call site's doc comment for why this exists and the measured
    /// quality difference. Returns `false` (never throws) on any failure —
    /// export unavailable for this asset, a corrupt/unusual source file,
    /// disk error — leaving the file at `replacing` completely untouched:
    /// the swap only happens via `FileManager.replaceItemAt`, and only
    /// after the trimmed file is fully written to a scratch path, so a
    /// failure partway through can never leave `replacing` missing OR
    /// leave an orphaned scratch file behind.
    private func losslessTrim(source: URL, startSeconds: Double, endSeconds: Double, replacing path: String) async -> Bool {
        let target = URL(fileURLWithPath: path)
        // Only ever swap AAC bytes into an AAC-named file. If the half's own
        // compression failed it is still `<name>.wav` — replacing that with
        // an m4a payload would leave a WAV-named file with AAC inside, which
        // AVAudioFile refuses to open by extension and a later migration
        // would try to "compress" again.
        guard target.pathExtension.lowercased() == "m4a" else { return false }
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough)
        else { return false }
        let scratch = target.deletingLastPathComponent()
            .appendingPathComponent(".lossless-\(UUID().uuidString.prefix(8)).m4a")
        export.timeRange = CMTimeRange(
            start: CMTime(seconds: startSeconds, preferredTimescale: 16_000),
            end: CMTime(seconds: endSeconds, preferredTimescale: 16_000))
        do {
            try await export.export(to: scratch, as: .m4a)
        } catch {
            AppLog.warn("repo", "lossless trim export failed, keeping decode+recompress result: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: scratch)
            return false
        }
        do {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: scratch)
            return true
        } catch {
            AppLog.warn("repo", "lossless trim produced but couldn't swap in: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: scratch)
            return false
        }
    }

    /// A short (20ms) linear ramp toward silence at one end of `samples`.
    /// Any join or cut point in raw PCM — merge()'s concatenation seam,
    /// split()'s cut — hands the AAC encoder audio that starts or ends at
    /// full, mid-utterance amplitude instead of easing up from/down to
    /// silence like a real recording's natural start/end does. Confirmed by
    /// direct sample analysis of a real split: the encoded boundary frame
    /// carries a dense burst of erratic sample-to-sample jumps in its first
    /// ~10ms — audible as a "robotic"/clicking artifact — that the
    /// recording's own true start, encoded through the exact same pipeline,
    /// does not have. Fading the raw samples before they ever reach the
    /// encoder removes the hard discontinuity the artifact comes from.
    private func fadeEdge(_ samples: ArraySlice<Float>, fadingIn: Bool) -> [Float] {
        var out = Array(samples)
        let n = out.count
        guard n > 0 else { return out }
        for i in 0..<n {
            let t = Float(i) / Float(n)
            out[i] *= fadingIn ? t : (1 - t)
        }
        return out
    }

    /// Frame count for `fadeEdge`'s 20ms ramp, clamped so it never exceeds
    /// the shortest side of a boundary sitting inside a very short recording.
    private func fadeFrameCount(_ sideLengths: Int...) -> Int {
        min(sideLengths.min() ?? 0, Int(0.02 * AudioDecoder.sampleRate))
    }

    /// Merge two recordings into a NEW one: audio concatenated (a then b),
    /// segments copied with b's timeline shifted by a's audio length and b's
    /// speaker keys remapped past a's so different people never collide
    /// ("SPEAKER_00" in each file is usually two different humans). "ME" is
    /// exempt — it is the same user in both recordings by definition.
    /// Originals are left untouched.
    @MainActor
    func merge(_ a: Recording, _ b: Recording) async throws -> Recording {
        // Chronological, not click order: the earlier-created recording is
        // the first half of the merged timeline — merging 9:03 "with" 9:01
        // must still play 9:01 first.
        // Taken before the swap: the folder of the recording the merge was
        // initiated from must win, not the earlier one's.
        let initiatorFolder = a.folder ?? b.folder
        // Its id now, before any await: the folder could be deleted meanwhile.
        let folderID = initiatorFolder?.id
        var a = a, b = b
        if b.createdAtMillis < a.createdAtMillis { swap(&a, &b) }
        // A just-stopped recording is saved and mergeable before its
        // background echo-cancel rebuild / AAC compression finishes — or
        // even starts: with auto-transcribe on it waits for the job to
        // decode the WAV first. Wait either source out (pending included)
        // so this doesn't read a file mid rebuild/delete.
        await postProcessTracker.waitUntilSettled(a.id)
        await postProcessTracker.waitUntilSettled(b.id)
        try Task.checkCancellation()
        // Either may have been deleted while the wait ran (tens of seconds
        // after a stop): reading a deleted model crashes SwiftData.
        guard !a.isDeleted, a.modelContext != nil, !b.isDeleted, b.modelContext != nil else {
            throw NSError(domain: "Merge", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "One of the recordings was deleted while the merge waited.")])
        }
        let pathA = a.audioPath, pathB = b.audioPath
        let decoder = AudioDecoder()
        let sa = try await decoder.decodeAll(file: URL(fileURLWithPath: pathA))
        let sb = try await decoder.decodeAll(file: URL(fileURLWithPath: pathB))
        guard !a.isDeleted, a.modelContext != nil, !b.isDeleted, b.modelContext != nil else {
            throw NSError(domain: "Merge", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "One of the recordings was deleted while the merge read it.")])
        }
        // Everything still needed from the sources, as values, now: the
        // awaits below take seconds and the Library stays usable, so a
        // source (or its folder) can be deleted under the merge.
        struct SegValue { var start, end: Double; var text: String; var speaker, speakerName: String? }
        func values(_ r: Recording) -> [SegValue] {
            r.segments.sorted { $0.startSeconds < $1.startSeconds }
                .map { SegValue(start: $0.startSeconds, end: $0.endSeconds, text: $0.text,
                                speaker: $0.speaker, speakerName: $0.speakerName) }
        }
        let segsA = values(a), segsB = values(b)
        let titleA = a.title, titleB = b.title
        let unnamed = TranscriptionJobManager.isUnnamed(titleA, appTitle: a.appTitle)
            && TranscriptionJobManager.isUnnamed(titleB, appTitle: b.appTitle)
        let createdB = b.createdAtMillis
        let startedA = Int64(a.startedAt.timeIntervalSince1970 * 1000)
        // Archived only when both sources were; taken now, as a value.
        let archivedStamp = a.isArchived && b.isArchived ? a.archivedAtMillis : nil
        let offsetSeconds = Double(sa.count) / AudioDecoder.sampleRate

        let dir = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcriberr/Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(
            "merged_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(8)).wav")
        // Fade across the join (see fadeEdge's doc comment) — a then b
        // meet at full amplitude on both sides otherwise.
        let mainFade = fadeFrameCount(sa.count, sb.count)
        do {
            try await offMain { try self.writeWav([
                sa[..<(sa.count - mainFade)],
                fadeEdge(sa[(sa.count - mainFade)...], fadingIn: false)[...],
                fadeEdge(sb[..<mainFade], fadingIn: true)[...],
                sb[mainFade...],
            ], to: url, format: try Self.monoFormat()) }
        } catch {
            rollbackMerge(nil, at: url)
            throw error
        }

        // Carry the meeting machinery. If BOTH sources have split tracks,
        // the merged recording is itself a full meeting: concatenate the
        // mic and sys tracks (padded/truncated to each half's mix length so
        // the shared timeline stays sample-exact) — a re-run then keeps ME
        // ground truth AND lets global diarization unify a colleague who
        // appears in both halves into one speaker.
        for kind in AudioCompressor.sidecarKinds {
            // AudioCompressor may have already transcoded either source's
            // sidecar to .m4a — check that before the pre-migration .wav.
            guard let ua = AudioCompressor.sidecarURL(for: URL(fileURLWithPath: pathA), kind: kind),
                  let ub = AudioCompressor.sidecarURL(for: URL(fileURLWithPath: pathB), kind: kind)
            else { continue }
            do {
                let rawA = try await decoder.decodeAll(file: ua)
                let ta = await offMain { self.aligned(rawA, to: sa.count) }
                let rawB = try await decoder.decodeAll(file: ub)
                let tb = await offMain { self.aligned(rawB, to: sb.count) }
                let trackFade = fadeFrameCount(ta.count, tb.count)
                try await offMain { try self.writeWav([
                    ta[..<(ta.count - trackFade)],
                    fadeEdge(ta[(ta.count - trackFade)...], fadingIn: false)[...],
                    fadeEdge(tb[..<trackFade], fadingIn: true)[...],
                    tb[trackFade...],
                ], to: url.deletingPathExtension().appendingPathExtension("\(kind).wav"), format: try Self.monoFormat()) }
            } catch {
                // A bad sidecar must not fail the whole merge — the mix is
                // the recording; tracks are an optimization.
                AppLog.warn("repo", "skipping \(kind) tracks in merge: \(error.localizedDescription)")
                try? FileManager.default.removeItem(
                    at: url.deletingPathExtension().appendingPathExtension("\(kind).wav"))
            }
        }
        // Me-timeline: union of whatever sides have one, b's shifted.
        var meAll: [[Double]] = []
        if let d = try? Data(contentsOf: sidecarPath(pathA, "me.json")),
           let iv = try? JSONDecoder().decode([[Double]].self, from: d) {
            meAll += iv.filter { $0.count == 2 }
        }
        if let d = try? Data(contentsOf: sidecarPath(pathB, "me.json")),
           let iv = try? JSONDecoder().decode([[Double]].self, from: d) {
            meAll += iv.filter { $0.count == 2 }.map { [$0[0] + offsetSeconds, $0[1] + offsetSeconds] }
        }
        if !meAll.isEmpty, let data = try? JSONEncoder().encode(meAll) {
            AppLog.attempt("repo", "writing the merged me.json") { try data.write(to: sidecarPath(url.path, "me.json")) }
        }
        if let log = MicMute.merged(MicMute.load(forMain: URL(fileURLWithPath: pathA)),
                                    MicMute.load(forMain: URL(fileURLWithPath: pathB)), offset: offsetSeconds) {
            MicMute.save(log, forMain: url)
        }

        // Save with the WAV path FIRST — compressing before the row exists
        // would widen the crash/quit window between "audio written to
        // disk" and "the DB knows about it" from a few statements to a
        // real, multi-second async transcode.
        let merged = Recording(
            title: "\(titleA) + \(titleB)",
            audioPath: url.path,
            // The meeting's date, as for split parts: when the later source ended.
            createdAtMillis: createdB,
            durationSeconds: Double(sa.count + sb.count) / AudioDecoder.sampleRate
        )
        // Stay where the sources live: merging inside a folder must not eject
        // the result to the unfiled root (the recording the merge was
        // initiated from wins when the two disagree).
        merged.folder = folderID.flatMap { id in
            try? context.fetch(FetchDescriptor<Folder>(predicate: #Predicate { $0.id == id })).first
        }
        // Archived only when both sources were: one from the Library brings
        // the result back to the Library.
        merged.archivedAtMillis = archivedStamp
        merged.startedAtMillis = startedA
        // Two unnamed recordings: a run may still name the result.
        if unnamed { merged.appTitle = merged.title }
        do {
            try save(merged)
        } catch {
            // `save` inserted the row before the failing save: left in the
            // context it would be written by the NEXT successful save of
            // anything — a library row over the audio deleted below.
            rollbackMerge(merged, at: url)
            throw error
        }

        // Remap b's SPEAKER_NN keys past a's highest index.
        var maxIdx = -1
        for seg in segsA {
            if let key = seg.speaker, key.hasPrefix("SPEAKER_"),
               let n = Int(key.dropFirst("SPEAKER_".count)) {
                maxIdx = max(maxIdx, n)
            }
        }
        var bMaxIdx = -1
        for seg in segsB {
            if let key = seg.speaker, key.hasPrefix("SPEAKER_"),
               let n = Int(key.dropFirst("SPEAKER_".count)) {
                bMaxIdx = max(bMaxIdx, n)
            }
        }
        // Tagged keys are numbered from 1 in every recording: b's TAGGED_1
        // is a different person from a's and gets a fresh key.
        let aKeys = Set(segsA.compactMap(\.speaker))
        var takenKeys = aKeys.union(segsB.compactMap(\.speaker))
        var taggedMap: [String: String] = [:]
        func remap(_ key: String?) -> String? {
            guard let key else { return nil }
            if key.hasPrefix(Self.taggedKeyPrefix), aKeys.contains(key) {
                if let mapped = taggedMap[key] { return mapped }
                let fresh = Self.newTaggedKey(taken: takenKeys)
                takenKeys.insert(fresh)
                taggedMap[key] = fresh
                return fresh
            }
            if key == "ME" { return key }               // same user in both
            if key.hasPrefix("SPEAKER_"), let n = Int(key.dropFirst("SPEAKER_".count)) {
                return String(format: "SPEAKER_%02d", n + maxIdx + 1)
            }
            if key == "GUEST" {
                // b's guest is (usually) a different human than a's guest —
                // give them a fresh key past everyone.
                return String(format: "SPEAKER_%02d", maxIdx + 1 + bMaxIdx + 1)
            }
            return key
        }

        var copies: [Segment] = []
        for seg in segsA {
            copies.append(Segment(startSeconds: seg.start, endSeconds: seg.end,
                                  text: seg.text, speaker: seg.speaker, speakerName: seg.speakerName))
        }
        for seg in segsB {
            copies.append(Segment(startSeconds: seg.start + offsetSeconds,
                                  endSeconds: seg.end + offsetSeconds,
                                  text: seg.text, speaker: remap(seg.speaker),
                                  speakerName: seg.speakerName))
        }
        // Persist the name map (remapped keys) so names survive re-runs of
        // the merged recording the same way they do on originals.
        var nameMap: [String: String] = [:]
        for seg in copies {
            if let k = seg.speaker, let n = seg.speakerName, nameMap[k] == nil { nameMap[k] = n }
        }
        if !nameMap.isEmpty, let data = try? JSONEncoder().encode(nameMap) {
            merged.speakerNamesJSON = String(decoding: data, as: UTF8.self)
        }
        if !copies.isEmpty {
            do {
                try appendSegments(copies, to: merged)
            } catch {
                // The row is already saved and backed up by now: without
                // this a failed append would leave a merged recording in the
                // library with its audio and none of its transcript.
                rollbackMerge(merged, at: url)
                throw error
            }
            // Same reason as split(): appendSegments skips the backup, and
            // the only recording.json so far was written by save() with no
            // segments — a merged recording that never gets re-run would
            // restore as an empty transcript.
            BackupService.backupRecording(merged)
        }
        // Reclaim disk space now that every WAV involved is fully written
        // AND the recording is safely persisted, transcript included: a quit
        // during a long transcode used to leave a finished-looking merge
        // with no lines. Bracketed with the busy
        // marker exactly as `split()` does: the compressor DELETES the WAV
        // the row currently points at, and without the marker a Run pressed
        // on the fresh merge would see `waitUntilIdle` return instantly and
        // open a file that was about to vanish mid-read.
        await postProcessTracker.markBusy(merged.id)
        let finalURL = await AudioCompressor.compressRecordingFiles(mainURL: url, includeSidecars: true)
        if finalURL != url {
            AppLog.attempt("repo", "pointing the merge at its compressed audio") { try updateAudioPath(finalURL, for: merged) }
        }
        await postProcessTracker.markIdle(merged.id)
        // The row was in the Library during the compression and can have
        // been deleted there.
        guard merged.modelContext != nil, !merged.isDeleted else {
            throw NSError(domain: "Merge", code: -3, userInfo: [NSLocalizedDescriptionKey:
                String(localized: "The merged recording was deleted while its audio was being compressed.")])
        }

        AppLog.info("repo", "merged '\(titleA)' + '\(titleB)' → \(finalURL.lastPathComponent) (\(copies.count) segments)")
        return merged
    }

    /// Undo a half-built merge: the row (segments cascade), its backup
    /// files, and every audio file the merge wrote under `url`'s base name
    /// — compressed or not, whichever stage it got to. Best effort; the
    /// original error is what the caller sees.
    private func rollbackMerge(_ merged: Recording?, at url: URL) {
        if let merged {
            // The id before the delete: a deleted, saved model is not read.
            let id = merged.id
            AppLog.attempt("repo", "deleting the rolled-back merge") { try delete(merged) }
            BackupService.removeBackups(for: id)
        }
        for ext in ["wav", "m4a", "mic.wav", "mic.m4a", "sys.wav", "sys.m4a", "me.json", "mute.json"] {
            try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension(ext))
        }
        AppLog.warn("repo", "merge rolled back: \(url.lastPathComponent)")
    }

    /// Split one recording into two NEW recordings at `atSeconds` (measured
    /// from the start of the audio). The inverse of `merge()`, and the same
    /// contract: the source recording is left completely untouched — callers
    /// that want it gone (the normal "cut this in two" flow) call
    /// `delete(_:)` themselves once the two halves look right.
    enum SplitError: LocalizedError {
        case pointOutsideRecording
        var errorDescription: String? {
            String(localized: "Split point must be inside the recording, away from either end.")
        }
    }

    @MainActor
    func split(_ recording: Recording, atSeconds: Double) async throws -> (first: Recording, second: Recording) {
        // Same race merge() guards against: a just-stopped recording is
        // saved and splittable before its background echo-cancel rebuild /
        // AAC compression finishes (or starts — pending included).
        await postProcessTracker.waitUntilSettled(recording.id)
        try Task.checkCancellation()
        // Snapshotted before the (multi-second) work below so a live
        // transcription job racing this call — clearSegments/appendSegments
        // on the SAME recording, from a Cancel that flipped the UI's
        // "isRunning" gate off while the job itself kept streaming — gets
        // caught instead of silently splitting a half-overwritten transcript.
        let sourceSegmentCount = recording.segments.count
        // Read now: the writes below leave the main actor for seconds, and
        // the recording can be deleted meanwhile.
        let sourceAudioPath = recording.audioPath
        let decoder = AudioDecoder()
        let samples = try await decoder.decodeAll(file: URL(fileURLWithPath: recording.audioPath))
        guard recording.modelContext != nil, !recording.isDeleted else {
            throw NSError(domain: "Split", code: -3, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The recording was deleted while it was being split.")])
        }
        let totalSeconds = Double(samples.count) / AudioDecoder.sampleRate
        // Keep both halves non-trivial — also rules out a point outside the
        // recording entirely.
        let minHalfSeconds = 0.25
        guard atSeconds >= minHalfSeconds, atSeconds <= totalSeconds - minHalfSeconds else {
            throw SplitError.pointOutsideRecording
        }
        let cutSample = min(samples.count, Int(atSeconds * AudioDecoder.sampleRate))
        let cutSeconds = Double(cutSample) / AudioDecoder.sampleRate

        let dir = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcriberr/Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let urlA = dir.appendingPathComponent("split_\(stamp)_a_\(UUID().uuidString.prefix(8)).wav")
        let urlB = dir.appendingPathComponent("split_\(stamp)_b_\(UUID().uuidString.prefix(8)).wav")
        // Until both halves are saved, a throw (a full disk under the second
        // half, the recording deleted meanwhile) must not leave their audio
        // on disk with no recording: about 230 MB per hour each.
        var halvesSaved = false
        defer {
            if !halvesSaved {
                for url in [urlA, urlB] { Self.removeSplitFiles(main: url) }
            }
        }
        // Fade across the cut (see fadeEdge's doc comment) — otherwise both
        // halves meet the cut at whatever amplitude the source happened to
        // be at, not silence.
        let mainFade = fadeFrameCount(cutSample, samples.count - cutSample)
        try await offMain { try self.writeWav([
            samples[..<(cutSample - mainFade)],
            fadeEdge(samples[(cutSample - mainFade)..<cutSample], fadingIn: false)[...],
        ], to: urlA, format: try Self.monoFormat()) }
        try await offMain { try self.writeWav([
            fadeEdge(samples[cutSample..<(cutSample + mainFade)], fadingIn: true)[...],
            samples[(cutSample + mainFade)...],
        ], to: urlB, format: try Self.monoFormat()) }

        // mic/sys sidecars and me.json, written BEFORE either Recording row
        // exists — same reasoning as merge(): a DB row must never point at
        // not-yet-finished on-disk state. The two sidecar kinds are fully
        // independent files, so decode them concurrently (same shape as the
        // AAC-compress step further down).
        let sidecarSamples: [String: [Float]] = await withTaskGroup(of: (String, [Float]?).self) { group in
            for kind in AudioCompressor.sidecarKinds {
                group.addTask {
                    guard let sidecar = AudioCompressor.sidecarURL(
                        for: URL(fileURLWithPath: sourceAudioPath), kind: kind) else { return (kind, nil) }
                    return (kind, try? await decoder.decodeAll(file: sidecar))
                }
            }
            var out: [String: [Float]] = [:]
            for await (kind, decoded) in group {
                if let decoded { out[kind] = decoded }
            }
            return out
        }
        for kind in AudioCompressor.sidecarKinds {
            guard let raw = sidecarSamples[kind] else { continue }
            let full = await offMain { self.aligned(raw, to: samples.count) }
            do {
                let trackFade = fadeFrameCount(cutSample, full.count - cutSample)
                try await offMain { try self.writeWav([
                    full[..<(cutSample - trackFade)],
                    fadeEdge(full[(cutSample - trackFade)..<cutSample], fadingIn: false)[...],
                ], to: urlA.deletingPathExtension().appendingPathExtension("\(kind).wav"), format: try Self.monoFormat()) }
                try await offMain { try self.writeWav([
                    fadeEdge(full[cutSample..<(cutSample + trackFade)], fadingIn: true)[...],
                    full[(cutSample + trackFade)...],
                ], to: urlB.deletingPathExtension().appendingPathExtension("\(kind).wav"), format: try Self.monoFormat()) }
            } catch {
                // A bad sidecar must not fail the whole split — the mix is
                // the recording; tracks are an optimization.
                AppLog.warn("repo", "skipping \(kind) tracks in split: \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: urlA.deletingPathExtension().appendingPathExtension("\(kind).wav"))
                try? FileManager.default.removeItem(at: urlB.deletingPathExtension().appendingPathExtension("\(kind).wav"))
            }
        }

        // ME-timeline: partition at the cut, clipping any interval that
        // straddles it. Unlike a transcript segment, this is acoustic data
        // with no text to lose — an exact clip is lossless.
        guard recording.modelContext != nil, !recording.isDeleted else {
            throw NSError(domain: "Split", code: -3, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The recording was deleted while it was being split.")])
        }
        if let d = try? Data(contentsOf: sidecarPath(recording.audioPath, "me.json")),
           let iv = try? JSONDecoder().decode([[Double]].self, from: d) {
            var meA: [[Double]] = []
            var meB: [[Double]] = []
            for pair in iv where pair.count == 2 {
                let (s, e) = (pair[0], pair[1])
                if e <= cutSeconds {
                    meA.append([s, e])
                } else if s >= cutSeconds {
                    meB.append([s - cutSeconds, e - cutSeconds])
                } else {
                    meA.append([s, cutSeconds])
                    meB.append([0, e - cutSeconds])
                }
            }
            if !meA.isEmpty, let data = try? JSONEncoder().encode(meA) {
                AppLog.attempt("repo", "writing the first part's me.json") { try data.write(to: sidecarPath(urlA.path, "me.json")) }
            }
            if !meB.isEmpty, let data = try? JSONEncoder().encode(meB) {
                AppLog.attempt("repo", "writing the second part's me.json") { try data.write(to: sidecarPath(urlB.path, "me.json")) }
            }
        }

        if let log = MicMute.load(forMain: URL(fileURLWithPath: recording.audioPath)) {
            let parts = MicMute.split(log, at: cutSeconds)
            MicMute.save(parts.first, forMain: urlA)
            MicMute.save(parts.second, forMain: urlB)
        }

        // Two parts of the same meeting: each keeps when it really ended.
        // createdAtMillis is the STOP time, so the second part keeps the
        // source's and the first ends earlier by what follows it. Stamping
        // "now" would move an August meeting to today in the Library, People
        // and Ask, and merging the parts back would put them in the wrong order.
        let firstEnd = recording.createdAtMillis - Int64((totalSeconds - cutSeconds) * 1000)
        let first = Recording(
            title: "\(recording.title) (1)", audioPath: urlA.path,
            createdAtMillis: firstEnd, durationSeconds: cutSeconds,
            sourceLanguage: recording.sourceLanguage,
            transcribedWithBackend: recording.transcribedWithBackend,
            transcribedWithModel: recording.transcribedWithModel,
            translateToEnglish: recording.translateToEnglish)
        let second = Recording(
            title: "\(recording.title) (2)", audioPath: urlB.path,
            createdAtMillis: recording.createdAtMillis, durationSeconds: totalSeconds - cutSeconds,
            sourceLanguage: recording.sourceLanguage,
            transcribedWithBackend: recording.transcribedWithBackend,
            transcribedWithModel: recording.transcribedWithModel,
            translateToEnglish: recording.translateToEnglish)
        let started = Int64(recording.startedAt.timeIntervalSince1970 * 1000)
        first.startedAtMillis = started
        // Counted back from the end when that is later: a pause, or the gap
        // between merged meetings, is not in the audio's length.
        second.startedAtMillis = max(started + Int64(cutSeconds * 1000),
                                     recording.createdAtMillis - Int64((totalSeconds - cutSeconds) * 1000))
        let unnamed = TranscriptionJobManager.isUnnamed(recording.title, appTitle: recording.appTitle)
        for half in [first, second] {
            if unnamed { half.appTitle = half.title }
            // Stay where the source lives, and keep its tags/run settings —
            // both halves are still the same underlying material.
            // Only a folder and tags still alive: one deleted mid-split would
            // be saved as a dangling relationship.
            half.folder = recording.folder.flatMap { $0.modelContext == nil ? nil : $0 }
            half.tags = recording.tags.filter { $0.modelContext != nil }
            // An archived meeting split in two stays in the Archive.
            half.archivedAtMillis = recording.archivedAtMillis
            half.runBackend = recording.runBackend
            half.runLanguages = recording.runLanguages
            half.runDiarize = recording.runDiarize
            half.runHybridDiarize = recording.runHybridDiarize
            half.runExpectedSpeakers = recording.runExpectedSpeakers
            half.runSpeakersExact = recording.runSpeakersExact
        }

        // Nothing past this point has any user-visible history yet — on any
        // failure, discard both freshly-created recordings rather than
        // strand them half-finished in the library.
        await postProcessTracker.markBusy(first.id)
        await postProcessTracker.markBusy(second.id)
        do {
            try save(first)
            try save(second)
            halvesSaved = true

            guard recording.modelContext != nil, !recording.isDeleted else {
                throw NSError(domain: "Split", code: -3, userInfo: [
                    NSLocalizedDescriptionKey: String(localized: "The recording was deleted while it was being split.")])
            }
            guard recording.segments.count == sourceSegmentCount else {
                throw NSError(domain: "Split", code: -2, userInfo: [
                    NSLocalizedDescriptionKey: String(localized: "The recording changed while splitting (a transcription may still be running) — try again.")
                ])
            }
            // Segments: whichever half contains an utterance's MIDPOINT gets
            // it whole (text can't be sliced). No speaker remap needed,
            // unlike merge — both halves share the source's own speaker keys.
            var segsA: [Segment] = []
            var segsB: [Segment] = []
            for seg in recording.segments.sorted(by: { $0.startSeconds < $1.startSeconds }) {
                let mid = (seg.startSeconds + seg.endSeconds) / 2
                if mid < cutSeconds {
                    segsA.append(Segment(startSeconds: seg.startSeconds,
                                         endSeconds: min(seg.endSeconds, cutSeconds),
                                         text: seg.text, language: seg.language,
                                         speaker: seg.speaker, speakerName: seg.speakerName))
                } else {
                    segsB.append(Segment(startSeconds: max(0, seg.startSeconds - cutSeconds),
                                         endSeconds: max(0, seg.endSeconds - cutSeconds),
                                         text: seg.text, language: seg.language,
                                         speaker: seg.speaker, speakerName: seg.speakerName))
                }
            }
            // Scoped to each half's OWN speakers, not the source's full map:
            // a name only still applies if that speaker key means the same
            // person, which a re-transcribed half — a DIFFERENT, truncated
            // audio range whose diarization can assign keys differently —
            // can no longer guarantee.
            func nameMap(for segs: [Segment]) -> [String: String] {
                var map: [String: String] = [:]
                for seg in segs {
                    if let k = seg.speaker, let n = seg.speakerName, map[k] == nil { map[k] = n }
                }
                return map
            }
            if let data = try? JSONEncoder().encode(nameMap(for: segsA)) {
                first.speakerNamesJSON = String(decoding: data, as: UTF8.self)
            }
            if let data = try? JSONEncoder().encode(nameMap(for: segsB)) {
                second.speakerNamesJSON = String(decoding: data, as: UTF8.self)
            }
            if !segsA.isEmpty { try appendSegments(segsA, to: first) }
            if !segsB.isEmpty { try appendSegments(segsB, to: second) }
            // appendSegments deliberately skips this (see its own doc
            // comment) on the assumption a later transcription run's
            // snapshotVersion will capture it — but these two recordings
            // may never get one, especially once the source is deleted.
            BackupService.backupRecording(first)
            BackupService.backupRecording(second)

            let sourcePath = recording.audioPath
            // Reclaim disk space now that every WAV involved is fully
            // written AND both recordings are safely persisted, transcripts
            // included (a quit mid-transcode must not leave empty halves). A failure
            // here must never cost the recording — AudioCompressor already
            // deleted the pre-compression WAV on success, so swallow (not
            // propagate), same as merge().
            async let ca = AudioCompressor.compressRecordingFiles(mainURL: urlA, includeSidecars: true)
            async let cb = AudioCompressor.compressRecordingFiles(mainURL: urlB, includeSidecars: true)
            let (finalA, finalB) = await (ca, cb)
            if finalA != urlA { AppLog.attempt("repo", "pointing the first part at its compressed audio") { try updateAudioPath(finalA, for: first) } }
            if finalB != urlB { AppLog.attempt("repo", "pointing the second part at its compressed audio") { try updateAudioPath(finalB, for: second) } }

            // Best-effort quality upgrade, main audio only: when the SOURCE
            // was itself already compressed, everything above just paid a
            // SECOND lossy AAC pass on top of the source's own first one —
            // measured on a real recording at ~6% RMS distortion against the
            // source (a single pass alone measures under 1%), audible as
            // "robotic"/clicking artifacts right where they'd be most
            // noticeable, since both halves start or end at whatever
            // amplitude the source happened to be at, never silence.
            // losslessTrim sidesteps re-encoding entirely via a bitstream
            // trim of the ORIGINAL file — confirmed lossless (0% distortion)
            // in the same test. Runs after everything else so a failure
            // here (source still a .wav, or export unavailable) can't cost
            // anything already committed — first/second already have a
            // fully valid, correct (just potentially lossier) audio file
            // either way.
            // Paths read here, not inside the `async let`s: those run as
            // child tasks off this thread, and a SwiftData model must not be
            // read there (the strict-concurrency audit flagged it).
            // A half deleted in the Library during the compression: no
            // upgrade for either, the parts keep their re-encoded audio.
            let bothKept = [first, second].allSatisfy { $0.modelContext != nil && !$0.isDeleted }
            let firstPath = bothKept ? first.audioPath : "", secondPath = bothKept ? second.audioPath : ""
            if bothKept, URL(fileURLWithPath: sourcePath).pathExtension.lowercased() == "m4a" {
                async let upgradedA = losslessTrim(
                    source: URL(fileURLWithPath: sourcePath),
                    startSeconds: 0, endSeconds: cutSeconds, replacing: firstPath)
                async let upgradedB = losslessTrim(
                    source: URL(fileURLWithPath: sourcePath),
                    startSeconds: cutSeconds, endSeconds: totalSeconds, replacing: secondPath)
                let (didA, didB) = await (upgradedA, upgradedB)
                if didA || didB {
                    AppLog.info("repo", "split: lossless trim upgraded main audio (first=\(didA), second=\(didB))")
                }
            }

            AppLog.info("repo", "split '\(recording.title)' at \(cutSeconds)s → "
                + "\(first.title) (\(segsA.count) segs) + \(second.title) (\(segsB.count) segs)")
        } catch {
            let firstID = first.id, secondID = second.id
            await postProcessTracker.markIdle(firstID)
            await postProcessTracker.markIdle(secondID)
            AppLog.attempt("repo", "deleting the rolled-back first part") { try delete(first) }
            AppLog.attempt("repo", "deleting the rolled-back second part") { try delete(second) }
            // Both halves were saved, so both have backup files; without
            // this `restore-backups` would bring them back as empty rows over
            // deleted audio (merge's rollback does the same).
            BackupService.removeBackups(for: firstID)
            BackupService.removeBackups(for: secondID)
            for url in [urlA, urlB] {
                for ext in ["wav", "m4a", "mic.wav", "mic.m4a", "sys.wav", "sys.m4a", "me.json", "mute.json"] {
                    try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension(ext))
                }
            }
            throw error
        }
        await postProcessTracker.markIdle(first.id)
        await postProcessTracker.markIdle(second.id)
        return (first, second)
    }

    func save(_ recording: Recording) throws {
        context.insert(recording)
        try context.save()
        BackupService.backupRecording(recording)
    }

    /// Repoints an already-saved recording at a post-write compression
    /// result (WAV → AAC). Always called AFTER `save(_:)` for that
    /// recording, never before — compressing before the row exists would
    /// widen the crash window between "audio written to disk" and "the DB
    /// knows about it" from a few synchronous statements to a real,
    /// multi-second async transcode.
    ///
    /// Callers reach this after a multi-second rebuild/transcode, and nothing
    /// stops the user deleting the recording meanwhile (Library, Detail) —
    /// writing into a deleted model is a SwiftData crash, and the backup
    /// rewrite would read one. Same guard as JobManager's.
    func updateAudioPath(_ url: URL, for recording: Recording) throws {
        guard !recording.isDeleted, recording.modelContext != nil else {
            AppLog.warn("repo", "recording deleted before its audio was repointed → \(url.lastPathComponent) left on disk")
            return
        }
        recording.audioPath = url.path
        try context.save()
        BackupService.backupRecording(recording)
    }

    func delete(_ recording: Recording) throws {
        let id = recording.id
        context.delete(recording)
        try context.save()
        removePendingTask(id)
    }

    // MARK: - Pending transcription queue

    /// The job queue, mirrored to the store so a quit (or crash, or an update
    /// relaunch) mid-queue doesn't silently forget the runs still waiting.
    /// One row per recording — `recordingId` is unique — so re-queuing the
    /// same recording replaces its row.
    @discardableResult
    func savePendingTask(for recording: Recording, params: TranscriptionRunner.Params) -> Bool {
        removePendingTask(recording.id, save: false)
        let task = PendingTask(
            recordingId: recording.id,
            backend: params.backend.rawValue,
            languages: params.languages.sorted().joined(separator: ","),
            translateTo: params.translateTo,
            diarize: params.diarize,
            expectedSpeakers: params.expectedSpeakers,
            hybridDiarize: params.hybridDiarize,
            // nil, not false, for an ordinary run: same as a pre-column row.
            keepVisibleUntilDone: params.keepVisibleUntilDone ? true : nil
        )
        context.insert(task)
        do {
            try context.save()
            return true
        } catch {
            // The run itself goes on from memory; it just won't resume after
            // a quit. The unsaved row is taken back out of the context so it
            // can't fail every later save of anything else.
            AppLog.error("repo", "queued run for '\(recording.title)' not persisted: \(error.localizedDescription)")
            context.delete(task)
            return false
        }
    }

    func removePendingTask(_ recordingId: UUID, save: Bool = true) {
        let descriptor = FetchDescriptor<PendingTask>(predicate: #Predicate { $0.recordingId == recordingId })
        let rows: [PendingTask]
        do {
            rows = try context.fetch(descriptor)
        } catch {
            AppLog.error("repo", "queued run lookup failed: \(error.localizedDescription)")
            return
        }
        guard !rows.isEmpty else { return }
        rows.forEach(context.delete)
        guard save else { return }
        do {
            try context.save()
        } catch {
            // The rows stay deleted in the context and go with its next
            // save; a stale one surviving a quit resumes a run whose
            // recording is checked again at launch.
            AppLog.error("repo", "removing queued run not persisted: \(error.localizedDescription)")
        }
    }

    /// Oldest first — the order they were queued in.
    func pendingTasks() -> [PendingTask] {
        (try? context.fetch(FetchDescriptor<PendingTask>(sortBy: [.init(\.queuedAtMillis)]))) ?? []
    }

    /// Append a chunk's worth of new segments to a recording (live transcribe).
    /// Carries over speaker-name mappings already on the recording.
    func appendSegments(_ segments: [Segment], to recording: Recording) throws {
        // uniquingKeysWith, NOT uniqueKeysWithValues — every segment of a
        // named speaker yields the same key and duplicate keys TRAP.
        let speakerNames: [String: String] = Dictionary(
            recording.segments
                .compactMap { seg -> (String, String)? in
                    guard let key = seg.speaker, let name = seg.speakerName, !name.isEmpty
                    else { return nil }
                    return (key, name)
                },
            uniquingKeysWith: { first, _ in first }
        )
        var names = speakerNames
        mergeStoredNames(recording, into: &names)
        for seg in segments {
            if let key = seg.speaker, seg.speakerName == nil {
                seg.speakerName = names[key]
            }
            seg.recording = recording
            context.insert(seg)
            recording.segments.append(seg)
        }
        // No BackupService call here: this runs on @MainActor once per
        // transcription CHUNK (JobManager's stream loop) — a codebase this
        // sensitive to main-thread SwiftData work (see the @MainActor
        // comment on JobManager.runOne) shouldn't also pay a synchronous
        // JSON-encode-and-atomic-write per chunk. context.save() above
        // already gives the live DB the same crash durability every chunk;
        // the file backup only needs to capture the FINISHED, authoritative
        // transcript, which snapshotVersion's backupVersion call does at
        // the end of every run.
        try context.save()
    }

    /// Drop existing segments before a fresh transcribe run.
    func clearSegments(of recording: Recording) throws {
        for old in recording.segments { context.delete(old) }
        recording.segments = []
        try context.save()
    }

    /// Which existing rows a second-pass refinement of [start, end] replaces:
    /// those fully inside the window AND on the refined chunk's own track.
    /// In a split-track meeting, mic and sys chunks share one timeline, so a
    /// splice by time alone would delete the OTHER track's rows in that
    /// window (the runner's own in-memory splice is same-track only too).
    /// The event carries no track, but a mic chunk's rows are all "ME" by
    /// construction and nothing else is before finalize, so the replacement
    /// tells us. An EMPTY replacement can't, so it replaces nothing: the
    /// run's `.done` payload is authoritative and reconciles it anyway.
    static func refinementReplaces(
        _ start: Double, _ end: Double, replacementSpeakers: [String?]
    ) -> (_ segStart: Double, _ segEnd: Double, _ speaker: String?) -> Bool {
        guard !replacementSpeakers.isEmpty else { return { _, _, _ in false } }
        let micTrack = replacementSpeakers.contains("ME")
        return { segStart, segEnd, speaker in
            segStart >= start && segEnd <= end && (speaker == "ME") == micTrack
        }
    }

    /// Replace the segments a refinement of [start, end] supersedes (see
    /// `refinementReplaces`) with the new ones. Used by the second-pass
    /// refinement loop.
    func replaceSegmentsInRange(
        _ start: Double,
        _ end: Double,
        with newSegments: [Segment],
        for recording: Recording
    ) throws {
        let replaces = Self.refinementReplaces(start, end, replacementSpeakers: newSegments.map(\.speaker))
        let toDelete = recording.segments.filter {
            replaces($0.startSeconds, $0.endSeconds, $0.speaker)
        }
        for old in toDelete {
            context.delete(old)
        }
        recording.segments.removeAll {
            replaces($0.startSeconds, $0.endSeconds, $0.speaker)
        }

        // Re-apply speaker-name mappings (same as appendSegments).
        // uniquingKeysWith, NOT uniqueKeysWithValues — every segment of a
        // named speaker yields the same key and duplicate keys TRAP.
        let speakerNames: [String: String] = Dictionary(
            recording.segments
                .compactMap { seg -> (String, String)? in
                    guard let key = seg.speaker, let name = seg.speakerName, !name.isEmpty
                    else { return nil }
                    return (key, name)
                },
            uniquingKeysWith: { first, _ in first }
        )
        var rangeNames = speakerNames
        mergeStoredNames(recording, into: &rangeNames)
        for seg in newSegments {
            if let key = seg.speaker, seg.speakerName == nil {
                seg.speakerName = rangeNames[key]
            }
            seg.recording = recording
            context.insert(seg)
            recording.segments.append(seg)
        }
        // No BackupService call here either — same per-chunk MainActor hot
        // path as appendSegments (the refinement pass's second-pass swap).
        try context.save()
    }

    /// Replace the entire transcript while preserving per-speaker user-edited names.
    func replaceSegments(_ segments: [Segment], for recording: Recording) throws {
        // uniquingKeysWith, NOT uniqueKeysWithValues — every segment of a
        // named speaker yields the same key and duplicate keys TRAP.
        let speakerNames: [String: String] = Dictionary(
            recording.segments
                .compactMap { seg -> (String, String)? in
                    guard let key = seg.speaker, let name = seg.speakerName, !name.isEmpty
                    else { return nil }
                    return (key, name)
                },
            uniquingKeysWith: { first, _ in first }
        )
        var names = speakerNames
        mergeStoredNames(recording, into: &names)

        for old in recording.segments {
            context.delete(old)
        }
        recording.segments = []

        for seg in segments {
            if let key = seg.speaker, seg.speakerName == nil {
                seg.speakerName = names[key]
            }
            seg.recording = recording
            context.insert(seg)
            recording.segments.append(seg)
        }
        try context.save()
        BackupService.backupRecording(recording)
    }

    /// A hand correction of one segment. Returns false when the text did not
    /// change. A failed save puts the old text back and throws: a swallowed
    /// failure would close the sheet with a correction that looks saved and
    /// is gone on the next launch.
    @discardableResult
    func correctSegment(_ segment: Segment, to text: String) throws -> Bool {
        let before = segment.text
        guard before != text else { return false }
        segment.text = text
        do {
            try context.save()
        } catch {
            segment.text = before
            throw error
        }
        return true
    }

    /// A recording carried on after a crash, merged: it takes the title the
    /// recording would have had, and the parts leave the Library. Their
    /// audio stays on disk, as with any deleted recording.
    func adoptJoin(_ joined: Recording, title: String, replacing parts: [Recording]) throws {
        joined.title = title
        joined.appTitle = title
        for part in parts where part.id != joined.id && !part.isDeleted && part.modelContext != nil {
            context.delete(part)
            removePendingTask(part.id, save: false)
        }
        try context.save()
    }

    /// The lines of `recording` other than `except` that have `change.old`
    /// as whole words: what "correct everywhere" would touch.
    func linesToCorrect(_ change: TranscriptCorrection.Change, in recording: Recording,
                        except: UUID? = nil) -> [Segment] {
        recording.segments
            .filter { $0.id != except && !TranscriptCorrection.ranges(of: change.old, in: $0.text).isEmpty }
            .sorted { $0.startSeconds < $1.startSeconds }
    }

    /// Make `change` in every other line of the recording, in one save.
    /// Returns each changed line with its text from before, or nothing when
    /// the save failed (every line is then put back as it was).
    @discardableResult
    func correctEverywhere(_ change: TranscriptCorrection.Change, in recording: Recording,
                           except: UUID? = nil) throws -> [(segment: Segment, before: String)] {
        var changed: [(segment: Segment, before: String)] = []
        for seg in linesToCorrect(change, in: recording, except: except) {
            let fixed = TranscriptCorrection.replacing(change.old, with: change.new, in: seg.text)
            guard fixed != seg.text else { continue }
            changed.append((seg, seg.text))
            seg.text = fixed
        }
        guard !changed.isEmpty else { return [] }
        do {
            try context.save()
        } catch {
            for (seg, before) in changed { seg.text = before }
            throw error
        }
        return changed
    }

    /// What made an output: kept on its OutputVersion.
    struct OutputProvenance {
        var engineLabel: String
        var systemPrompt: String
        var userPrompt: String
    }

    /// The one write path for a generated output: PostProcessor goes
    /// through here too, so what the tests cover is what production runs.
    /// The output it replaces is kept as an OutputVersion first (one made
    /// by an older build has none yet), and the new one gets its own.
    func replaceOutput(_ doc: OutputDoc, for recording: Recording,
                       provenance: OutputProvenance? = nil) throws {
        for old in recording.outputs where old.presetId == doc.presetId {
            archive(presetId: old.presetId, title: old.title, markdown: old.markdown,
                    createdAtMillis: old.createdAtMillis, provenance: nil, in: recording)
        }
        // Delete any existing output for the same preset, from the context
        // AND the relationship array: a context delete alone does not drop
        // it from `recording.outputs` until the next fetch.
        for old in recording.outputs where old.presetId == doc.presetId {
            context.delete(old)
        }
        recording.outputs.removeAll { $0.presetId == doc.presetId }
        doc.recording = recording
        context.insert(doc)
        recording.outputs.append(doc)
        archive(presetId: doc.presetId, title: doc.title, markdown: doc.markdown,
                createdAtMillis: doc.createdAtMillis, provenance: provenance, in: recording)
        try context.save()
        BackupService.backupOutput(doc, recordingId: recording.id)
    }

    /// A version of this text for this preset, unless one exists. Same text
    /// is the same output: a restore swaps an existing version back in and
    /// adds none.
    private func archive(presetId: String, title: String, markdown: String, createdAtMillis: Int64,
                         provenance: OutputProvenance?, in recording: Recording) {
        guard !recording.outputVersions.contains(where: { $0.presetId == presetId && $0.markdown == markdown })
        else { return }
        let v = OutputVersion(presetId: presetId, title: title, markdown: markdown,
                              createdAtMillis: createdAtMillis,
                              engineLabel: provenance?.engineLabel,
                              systemPrompt: provenance?.systemPrompt,
                              userPrompt: provenance?.userPrompt)
        v.recording = recording
        context.insert(v)
        recording.outputVersions.append(v)
    }

    /// Earlier and current outputs of one preset, newest first.
    func outputVersions(presetId: String, in recording: Recording) -> [OutputVersion] {
        recording.outputVersions
            .filter { $0.presetId == presetId }
            .sorted { $0.createdAtMillis > $1.createdAtMillis }
    }

    /// Makes an earlier output the current one again. The one it replaces
    /// stays in the history.
    func restoreOutput(_ version: OutputVersion, to recording: Recording) throws {
        let current = recording.outputs.first { $0.presetId == version.presetId }
        guard current?.markdown != version.markdown else { return }
        let doc = OutputDoc(presetId: version.presetId, title: current?.title ?? version.title,
                            markdown: version.markdown,
                            // Now, not the version's date: restore-backups keeps
                            // the newest output per preset, and the old date
                            // would bring back the output this restore replaced.
                            // The history keeps the original date (same text).
                            createdAtMillis: Int64(Date().timeIntervalSince1970 * 1000))
        try replaceOutput(doc, for: recording)
    }

    /// Removes one earlier output. The current one cannot be deleted here.
    func deleteOutputVersion(_ version: OutputVersion, from recording: Recording) throws {
        if recording.outputs.contains(where: { $0.presetId == version.presetId && $0.markdown == version.markdown }) {
            return
        }
        recording.outputVersions.removeAll { $0.id == version.id }
        context.delete(version)
        try context.save()
    }

    // MARK: - Transcript versions

    /// Codable shape for TranscriptVersion.segmentsJSON.
    struct VersionSegment: Codable, Equatable {
        var start: Double
        var end: Double
        var text: String
        var speaker: String?
        var speakerName: String?
    }

    /// Snapshot the recording's CURRENT transcript as an immutable version
    /// tagged with the engine that produced it. Called after a run completes,
    /// and defensively BEFORE a new run wipes the previous transcript.
    /// Deduplicates: identical content to the newest stored version is skipped.
    func snapshotVersion(of recording: Recording, engineId: String, engineLabel: String) throws {
        let sorted = recording.segments.sorted { $0.startSeconds < $1.startSeconds }
        guard !sorted.isEmpty else { return }
        // A run calls this at most twice (rescue-snapshot the outgoing
        // transcript, then snapshot the finished one) — unlike
        // appendSegments/replaceSegmentsInRange, it's never a per-chunk hot
        // path, so it's the right place to also refresh recording.json with
        // the transcript's CURRENT state (title/folder/tags/segments),
        // independent of whether this particular version turns out to be a
        // dedup no-op below.
        defer { BackupService.backupRecording(recording) }
        let payload = sorted.map {
            VersionSegment(start: $0.startSeconds, end: $0.endSeconds, text: $0.text,
                           speaker: $0.speaker, speakerName: $0.speakerName)
        }
        // Canonical key order for storage. JSONEncoder's default key order is
        // NOT stable across encodes of the same value (it varies with heap
        // layout). Measured in a standalone reproduction: 131/150 duplicate
        // saves with string-compare dedup, 0/300 with content compare. That
        // instability causes test flakes and same-second duplicate versions.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(payload), as: UTF8.self)
        // Dedup by DECODED content, never by string equality: legacy rows
        // were stored with arbitrary key order and would never string-match.
        // Checked against both the relationship array and a store fetch:
        // either view seeing the duplicate is enough.
        //
        // SEGMENT COUNT FIRST, and pushed into the fetch predicate. This runs
        // on the main actor at the START of every re-run, and an unfiltered
        // fetch would hydrate EVERY version row in the whole store and
        // JSON-decode all of them: megabytes of decoding for a library of
        // any size, and the app freezes for a moment right after pressing
        // Run. A version with a different segment count
        // can never be an identical version, so the count is a free,
        // conclusive reject that leaves only a handful of rows to decode.
        let recID = recording.persistentModelID
        let count = payload.count
        let descriptor = FetchDescriptor<TranscriptVersion>(
            predicate: #Predicate { $0.segmentCount == count }
        )
        let fetched = (try? context.fetch(descriptor)) ?? []
        // Owner-scoped, both views. Accepting a fetched row whose inverse
        // hydrated as nil would let a DIFFERENT recording's identical
        // transcript count as "already snapshotted" (two imports of the same
        // audio, or two runs of the same dictated phrase): the second
        // recording would silently get no version at all, leaving
        // healEmptyTranscripts nothing to restore after an
        // interrupted run. A stray duplicate row is cheap; a missing version
        // is the only copy of a transcript.
        let dup = recording.versions.contains { $0.segmentCount == count && decodeVersion($0) == payload }
            || fetched.contains {
                $0.recording?.persistentModelID == recID && decodeVersion($0) == payload
            }
        if dup {
            AppLog.info("repo", "version snapshot skipped — identical version exists")
            return
        }
        let version = TranscriptVersion(
            engineId: engineId,
            engineLabel: engineLabel,
            segmentCount: payload.count,
            segmentsJSON: json
        )
        version.recording = recording
        context.insert(version)
        recording.versions.append(version)
        try context.save()
        BackupService.backupVersion(id: version.id, recordingId: recording.id, engineId: engineId,
                                     engineLabel: engineLabel, createdAtMillis: version.createdAtMillis,
                                     segments: payload)
        AppLog.info("repo", "version saved: \(engineId) · \(payload.count) segments")
    }

    func decodeVersion(_ version: TranscriptVersion) -> [VersionSegment] {
        (try? JSONDecoder().decode([VersionSegment].self,
                                   from: Data(version.segmentsJSON.utf8))) ?? []
    }

    /// Swap a stored version back in as the live transcript. The live one
    /// is saved as a version first: hand edits made since the last run exist
    /// nowhere else. Identical content is skipped by the snapshot's dedup,
    /// and an empty transcript (healEmptyTranscripts) is never saved.
    func restoreVersion(_ version: TranscriptVersion, to recording: Recording) throws {
        try snapshotVersion(of: recording, engineId: "manual-before-restore",
                            engineLabel: "Before restore")
        let segs = decodeVersion(version).map {
            Segment(startSeconds: $0.start, endSeconds: $0.end, text: $0.text,
                    speaker: $0.speaker, speakerName: $0.speakerName)
        }
        // The disputes belong to the run being replaced: left in place they
        // would underline matching words of the restored text.
        recording.disputesJSON = nil
        try replaceSegments(segs, for: recording)
    }

    /// Self-heal after an interrupted run: a run wipes segments up-front and
    /// streams new ones in; if the app quit mid-run (update, crash), the
    /// recording is left with ZERO segments while its versions still hold the
    /// last good transcript. Restore the newest version for every such
    /// recording. Returns how many were healed.
    @discardableResult
    func healEmptyTranscripts() -> Int {
        guard let all = try? self.all() else { return 0 }
        var healed = 0
        for rec in all where rec.segments.isEmpty {
            guard let newest = rec.versions.max(by: { $0.createdAtMillis < $1.createdAtMillis })
            else { continue }
            if AppLog.attempt("repo", "healing '\(rec.title)' from its newest version", { try restoreVersion(newest, to: rec) }) != nil {
                healed += 1
                AppLog.info("repo", "healed empty transcript for '\(rec.title)' from \(newest.engineId) version (\(newest.segmentCount) segments)")
            }
        }
        return healed
    }

    /// Self-heal a crash between "compressor deleted <base>.wav" and "row
    /// repointed at <base>.m4a" (post-record compression, merge, split): the
    /// row points at a file that is gone while its compressed twin sits right
    /// next to it — the Library can't play it and a resumed run drops it as
    /// "audio missing". Also the reverse, for the mix rebuilder's backfill
    /// (stale .m4a removed, rebuilt .wav in place, row not yet repointed).
    /// Launch-time only, before pending runs resume. Returns how many were healed.
    @discardableResult
    func healMissingAudioPaths() -> Int {
        guard let all = try? self.all() else { return 0 }
        var healed = 0
        for rec in all {
            guard let url = Self.healedAudioURL(for: rec.audioPath,
                                                fileExists: FileManager.default.fileExists(atPath:))
            else { continue }
            let gone = URL(fileURLWithPath: rec.audioPath).lastPathComponent
            do {
                try updateAudioPath(url, for: rec)
            } catch {
                AppLog.error("repo", "could not repoint '\(rec.title)' at \(url.lastPathComponent): \(error.localizedDescription)")
                continue
            }
            // updateAudioPath returns without a change for a deleted row.
            guard rec.modelContext != nil, rec.audioPath == url.path else { continue }
            AppLog.info("repo", "repointed '\(rec.title)' at \(url.lastPathComponent) — \(gone) is gone")
            healed += 1
        }
        return healed
    }

    /// The sibling a missing main audio file was compressed to (or rebuilt
    /// as), if any. nil while the file the row names still exists.
    static func healedAudioURL(for path: String, fileExists: (String) -> Bool) -> URL? {
        guard !fileExists(path) else { return nil }
        let url = URL(fileURLWithPath: path)
        let twin: String
        switch url.pathExtension.lowercased() {
        case "wav": twin = "m4a"
        case "m4a": twin = "wav"
        default: return nil
        }
        let candidate = url.deletingPathExtension().appendingPathExtension(twin)
        return fileExists(candidate.path) ? candidate : nil
    }

    func deleteVersion(_ version: TranscriptVersion, from recording: Recording) throws {
        recording.versions.removeAll { $0.id == version.id }
        context.delete(version)
        try context.save()
    }

    /// Stored user-entered name map (survives wipes; keys are stable for the
    /// same audio because clustering is deterministic).
    /// Prefix of speaker keys made by tagging a line with a name no speaker
    /// of the recording has. PeopleNamer leaves them alone: the user said
    /// who that is.
    static let taggedKeyPrefix = "TAGGED_"

    /// Who said one line, set by hand in the transcript: that line moves to
    /// the speaker of that name (an existing speaker of this recording, any
    /// case), or to a new speaker of its own. The rest of the recording is
    /// untouched; renaming a whole speaker stays with the speaker chips.
    func tagSegment(_ segment: Segment, as name: String, in recording: Recording) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OrganizeError.emptyName }
        let stored = storedSpeakerNames(recording)
        var display: [String: String] = [:]
        for s in recording.segments {
            if let key = s.speaker, display[key] == nil, let n = s.speakerName ?? stored[key], !n.isEmpty { display[key] = n }
        }
        let key = display.sorted { $0.key < $1.key }
            .first { $0.value.caseInsensitiveCompare(trimmed) == .orderedSame }?.key
            ?? Self.newTaggedKey(taken: Set(recording.segments.compactMap(\.speaker)).union(stored.keys))
        var map = stored
        if map[key] == nil { map[key] = display[key] ?? trimmed }
        if let data = try? JSONEncoder().encode(map) {
            recording.speakerNamesJSON = String(decoding: data, as: UTF8.self)
        }
        segment.speaker = key
        segment.speakerName = display[key] ?? trimmed
        try context.save()
        BackupService.backupRecording(recording)
    }

    /// The line moves to an existing speaker key of the recording.
    func tagSegment(_ segment: Segment, toSpeaker key: String, in recording: Recording) throws {
        let name = recording.segments.first { $0.speaker == key && ($0.speakerName?.isEmpty == false) }?.speakerName
            ?? storedSpeakerNames(recording)[key]
        segment.speaker = key
        segment.speakerName = name
        try context.save()
        BackupService.backupRecording(recording)
    }

    /// The line has no speaker.
    func untagSegment(_ segment: Segment, in recording: Recording) throws {
        segment.speaker = nil
        segment.speakerName = nil
        try context.save()
        BackupService.backupRecording(recording)
    }

    static func newTaggedKey(taken: Set<String>) -> String {
        var n = 1
        while taken.contains("\(taggedKeyPrefix)\(n)") { n += 1 }
        return "\(taggedKeyPrefix)\(n)"
    }

    func storedSpeakerNames(_ recording: Recording) -> [String: String] {
        guard let js = recording.speakerNamesJSON,
              let map = try? JSONDecoder().decode([String: String].self, from: Data(js.utf8))
        else { return [:] }
        return map
    }

    private func mergeStoredNames(_ recording: Recording, into names: inout [String: String]) {
        for (k, v) in storedSpeakerNames(recording) where names[k] == nil { names[k] = v }
    }

    /// Fold one diarized speaker into another: every segment relabeled, the
    /// target's display name applied, the stored name map cleaned up. The
    /// two-click cure for the clusterer's last stubborn split.
    func mergeSpeakers(_ from: String, into target: String, in recording: Recording) throws {
        guard from != target else { return }
        let stored = storedSpeakerNames(recording)
        func namedInSegments(_ key: String) -> String? {
            recording.segments.first {
                $0.speaker == key && $0.speakerName?.isEmpty == false
            }?.speakerName
        }
        // Fall back to the SOURCE speaker's name when the target has none.
        // The merge menu is offered in both directions, so "Sarah → merge
        // into SPEAKER_01" is one click away. Without the fallback it would
        // overwrite every one of Sarah's segments with a nil name and then
        // drop her from the stored map, erasing a hand-typed name with no
        // way back.
        let targetName = stored[target] ?? namedInSegments(target)
            ?? stored[from] ?? namedInSegments(from)
        for seg in recording.segments where seg.speaker == from {
            seg.speaker = target
        }
        // Applied to the whole merged group, not just the relabelled half —
        // otherwise a name rescued from the source speaker would show on her
        // turns and nowhere else.
        for seg in recording.segments where seg.speaker == target {
            seg.speakerName = targetName
        }
        var map = storedSpeakerNames(recording)
        map.removeValue(forKey: from)
        if let targetName { map[target] = targetName }
        if let data = try? JSONEncoder().encode(map) {
            recording.speakerNamesJSON = String(decoding: data, as: UTF8.self)
        }
        try context.save()
        BackupService.backupRecording(recording)
        AppLog.info("repo", "merged speaker \(from) → \(target) in '\(recording.title)'")
    }

    /// Every line said by `name`, across the library: the person page's
    /// meetings. One fetch instead of walking each recording's segments.
    /// Recordings with at least one diarized line, by id: a fetch of lines,
    /// not a walk through every recording's segments.
    func recordingIdsWithSpeakers() throws -> [UUID] {
        let lines = try context.fetch(FetchDescriptor<Segment>(predicate: #Predicate { $0.speaker != nil }))
        var seen = Set<UUID>(), out: [UUID] = []
        for s in lines { if let r = s.recording, !r.isDeleted, seen.insert(r.id).inserted { out.append(r.id) } }
        return out
    }

    /// Every named line, grouped by name in lower case: the People overview
    /// in one fetch instead of one per person.
    func segmentsByNamedSpeaker() throws -> [String: [Segment]] {
        let lines = try context.fetch(FetchDescriptor<Segment>(predicate: #Predicate { $0.speakerName != nil }))
        return Dictionary(grouping: lines) { $0.speakerName?.lowercased() ?? "" }
    }

    /// Every line under one diarized speaker key, across the library.
    func segments(speakerKey key: String) throws -> [Segment] {
        try context.fetch(FetchDescriptor<Segment>(predicate: #Predicate { $0.speaker == key }))
    }

    /// Any case: "kate" typed by hand is Kate.
    func segments(spokenBy name: String) throws -> [Segment] {
        let descriptor = FetchDescriptor<Segment>(predicate: #Predicate {
            $0.speakerName.flatMap { $0.localizedStandardContains(name) } == true
        })
        return try context.fetch(descriptor).filter {
            $0.speakerName?.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    /// A saved person was renamed or merged: every line and stored name
    /// that says `old` says `new` from now on. Returns the recordings
    /// touched, for their transcript files to be rewritten.
    @discardableResult
    func renameSpeakerEverywhere(_ old: String, to new: String) throws -> [Recording] {
        guard old != new else { return [] }
        var touched: [UUID: Recording] = [:]
        for seg in try segments(spokenBy: old) {
            guard let r = seg.recording, !r.isDeleted else { continue }
            seg.speakerName = new
            touched[r.id] = r
        }
        for r in touched.values {
            var map = storedSpeakerNames(r)
            for (k, v) in map where v.caseInsensitiveCompare(old) == .orderedSame { map[k] = new }
            if let data = try? JSONEncoder().encode(map) {
                r.speakerNamesJSON = String(decoding: data, as: UTF8.self)
            }
            // Saved versions too: restoring one must not bring the old name back.
            for v in r.versions {
                guard var segs = try? JSONDecoder().decode([VersionSegment].self, from: Data(v.segmentsJSON.utf8)),
                      segs.contains(where: { $0.speakerName?.caseInsensitiveCompare(old) == .orderedSame }) else { continue }
                for i in segs.indices where segs[i].speakerName?.caseInsensitiveCompare(old) == .orderedSame {
                    segs[i].speakerName = new
                }
                if let data = try? JSONEncoder().encode(segs) { v.segmentsJSON = String(decoding: data, as: UTF8.self) }
            }
        }
        // Saved versions of recordings whose current lines no longer carry
        // the name (a re-run since) still may: restoring one must not bring
        // the old name back either.
        let others = (try? context.fetch(FetchDescriptor<TranscriptVersion>())) ?? []
        for v in others where v.recording.map({ touched[$0.id] == nil }) ?? false
            && v.segmentsJSON.range(of: old, options: .caseInsensitive) != nil {
            guard var segs = try? JSONDecoder().decode([VersionSegment].self, from: Data(v.segmentsJSON.utf8)) else { continue }
            var changed = false
            for i in segs.indices where segs[i].speakerName?.caseInsensitiveCompare(old) == .orderedSame {
                segs[i].speakerName = new
                changed = true
            }
            if changed, let data = try? JSONEncoder().encode(segs) { v.segmentsJSON = String(decoding: data, as: UTF8.self) }
        }
        try context.save()
        for r in touched.values { BackupService.backupRecording(r) }
        AppLog.info("repo", "renamed speaker '\(old)' → '\(new)' in \(touched.count) recordings")
        return Array(touched.values)
    }

    func setSpeakerName(_ name: String?, for speakerKey: String, in recording: Recording) throws {
        var map = storedSpeakerNames(recording)
        map[speakerKey] = name
        if let data = try? JSONEncoder().encode(map) {
            recording.speakerNamesJSON = String(decoding: data, as: UTF8.self)
        }
        try setSpeakerNameLegacy(name, for: speakerKey, in: recording)
        if name != nil { try foldSameNamedSpeakers(in: recording) }
    }

    /// Speakers of one recording that carry the same name are one person:
    /// the diarizer splitting a voice, or lines tagged with a name before a
    /// speaker got it, would show as two "Alex" chips whose voice cannot be
    /// learned as one. They are merged, into the microphone's own key first,
    /// then a diarized speaker, then a tagged one.
    @discardableResult
    func foldSameNamedSpeakers(in recording: Recording) throws -> Int {
        var byName: [String: [String]] = [:]
        for s in recording.segments.sorted(by: { $0.startSeconds < $1.startSeconds }) {
            guard let key = s.speaker, let name = s.speakerName?.lowercased(), !name.isEmpty else { continue }
            if !(byName[name]?.contains(key) ?? false) { byName[name, default: []].append(key) }
        }
        var folded = 0
        for keys in byName.values where keys.count > 1 {
            let target = keys.first { $0 == "ME" }
                ?? keys.first { !$0.hasPrefix(Self.taggedKeyPrefix) } ?? keys[0]
            for key in keys where key != target {
                try mergeSpeakers(key, into: target, in: recording)
                folded += 1
            }
        }
        if folded > 0 { AppLog.info("repo", "folded \(folded) same-named speakers in '\(recording.title)'") }
        return folded
    }

    private func setSpeakerNameLegacy(_ name: String?, for speakerKey: String, in recording: Recording) throws {
        for seg in recording.segments where seg.speaker == speakerKey {
            seg.speakerName = name
        }
        try context.save()
        BackupService.backupRecording(recording)
    }

    // MARK: - Folders

    enum OrganizeError: LocalizedError {
        case emptyName
        case duplicateName(String)

        var errorDescription: String? {
            switch self {
            case .emptyName: return String(localized: "Name cannot be empty.")
            case .duplicateName(let n): return String(localized: "'\(n)' already exists.", comment: "A folder or tag name that is taken")
            }
        }
    }

    func folders() throws -> [Folder] {
        let descriptor = FetchDescriptor<Folder>(
            sortBy: [.init(\.sortOrder), .init(\.name)]
        )
        return try context.fetch(descriptor)
    }

    @discardableResult
    /// `allowReserved` is for dictation alone, which owns the "Dictation"
    /// folder and creates it on its first save.
    func createFolder(named name: String, allowReserved: Bool = false) throws -> Folder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OrganizeError.emptyName }
        let existing = try folders()
        // "Dictation" is recognised by name: a user folder called that
        // would turn into dictation history and hide its recordings.
        if existing.contains(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame })
            || (!allowReserved && trimmed.caseInsensitiveCompare(Folder.dictationName) == .orderedSame) {
            throw OrganizeError.duplicateName(trimmed)
        }
        let folder = Folder(name: trimmed,
                            sortOrder: (existing.map(\.sortOrder).max() ?? -1) + 1)
        context.insert(folder)
        try context.save()
        return folder
    }

    func renameFolder(_ folder: Folder, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OrganizeError.emptyName }
        if try folders().contains(where: {
            $0.id != folder.id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) || (!folder.isDictation && trimmed.caseInsensitiveCompare(Folder.dictationName) == .orderedSame) {
            throw OrganizeError.duplicateName(trimmed)
        }
        folder.name = trimmed
        try context.save()
        // Each backup names its folder: restore-backups would bring the old name back.
        folder.recordings.forEach(BackupService.backupRecording)
    }

    /// Recordings survive (nullify delete rule clears their `folder`).
    func deleteFolder(_ folder: Folder) throws {
        let recordings = folder.recordings
        context.delete(folder)
        try context.save()
        // Rewritten without the folder, or restore-backups recreates it.
        recordings.forEach(BackupService.backupRecording)
    }

    /// nil = remove from its folder.
    func move(_ recording: Recording, to folder: Folder?) throws {
        recording.folder = folder
        try context.save()
        BackupService.backupRecording(recording)
    }

    // MARK: - Archive

    /// Moves recordings to the Archive. They keep their folder and tags.
    /// Dictation history is not archived: it already has its own place.
    @discardableResult
    func archive(_ recordings: [Recording], now: Date = Date()) throws -> Int {
        let stamp = Int64(now.timeIntervalSince1970 * 1000)
        let todo = recordings.filter { !$0.isArchived && $0.folder?.isDictation != true && !$0.isDeleted }
        guard !todo.isEmpty else { return 0 }
        for rec in todo { rec.archivedAtMillis = stamp }
        try context.save()
        todo.forEach(BackupService.backupRecording)
        return todo.count
    }

    /// Brings recordings back to the Library, into the folder they were in.
    @discardableResult
    func restore(_ recordings: [Recording]) throws -> Int {
        let todo = recordings.filter { $0.isArchived && !$0.isDeleted }
        guard !todo.isEmpty else { return 0 }
        for rec in todo { rec.archivedAtMillis = nil }
        try context.save()
        todo.forEach(BackupService.backupRecording)
        return todo.count
    }

    /// Every recording of a folder to the Archive (the folder stays, empty
    /// in the Library, and fills the Archive's view of it).
    @discardableResult
    func archive(folder: Folder) throws -> Int {
        try archive(folder.recordings)
    }

    // MARK: - Tags

    func tags() throws -> [Tag] {
        let descriptor = FetchDescriptor<Tag>(sortBy: [.init(\.name)])
        return try context.fetch(descriptor)
    }

    /// Find-or-create by trimmed, case-insensitive name; no-op if already applied.
    @discardableResult
    func addTag(named name: String, to recording: Recording) throws -> Tag {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OrganizeError.emptyName }
        let tag: Tag
        if let existing = try tags().first(where: {
            $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            tag = existing
        } else {
            tag = Tag(name: trimmed)
            context.insert(tag)
        }
        if !recording.tags.contains(where: { $0.id == tag.id }) {
            recording.tags.append(tag)
        }
        try context.save()
        BackupService.backupRecording(recording)
        return tag
    }

    /// Removing the last usage deletes the orphaned Tag so the tag namespace
    /// stays tidy.
    func removeTag(_ tag: Tag, from recording: Recording) throws {
        recording.tags.removeAll { $0.id == tag.id }
        // The inverse may not have caught up yet: this recording counts as gone.
        if tag.recordings.allSatisfy({ $0.id == recording.id }) {
            context.delete(tag)
        }
        try context.save()
        BackupService.backupRecording(recording)
    }

    /// Diff-based bulk edit: applies exactly `names` (find-or-create each),
    /// removing anything else and pruning orphans.
    func setTags(_ names: [String], on recording: Recording) throws {
        let wanted = names
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let current = recording.tags
        let stale = current.filter { tag in
            !wanted.contains { $0.caseInsensitiveCompare(tag.name) == .orderedSame }
        }
        for tag in stale {
            try removeTag(tag, from: recording)
        }
        for name in wanted {
            try addTag(named: name, to: recording)
        }
    }
}

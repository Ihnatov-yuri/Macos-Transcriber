import Foundation
import AVFoundation
import Observation

/// Mirror of `audio/AudioPlayerController.kt` and Android's PlayerBar.
/// AVPlayer-backed playback with position tracking for transcript highlight + scrub.
/// Not `@MainActor`: same `_SwiftData_SwiftUI` interaction as
/// `AppContainer` / `WavRecorder`.
@Observable
nonisolated final class AudioPlayerController: @unchecked Sendable {
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPlaying: Bool = false

    /// Playback speed, kept across recordings and launches.
    private(set) var rate: Float = AudioPlayerController.storedRate
    static let rates: [Float] = [1, 1.25, 1.5, 1.75, 2, 0.75]
    private static let rateKey = "player.rate"
    private static var storedRate: Float {
        let r = UserDefaults.standard.float(forKey: rateKey)
        return rates.contains(r) ? r : 1
    }

    /// The next speed in `rates`, applied at once while playing.
    func cycleRate() {
        let i = Self.rates.firstIndex(of: rate) ?? 0
        setRate(Self.rates[(i + 1) % Self.rates.count])
    }

    func setRate(_ r: Float) {
        rate = r
        UserDefaults.standard.set(r, forKey: Self.rateKey)
        // `play()` starts at `defaultRate`; a playing item changes now.
        player?.defaultRate = r
        if isPlaying { player?.rate = r }
    }

    /// Moves the playhead by `seconds` (negative goes back).
    func skip(_ seconds: Double) { seek(to: currentTime + seconds) }

    /// Lazy-build peak amplitude buckets for the waveform scrubber (200 buckets).
    private(set) var waveform: [Float] = []
    /// The in-flight peak extraction, cancelled when another file loads.
    /// Otherwise clicking through a few long meetings leaves one full decode
    /// per click running to the end, each result then thrown away.
    @ObservationIgnored private var waveformTask: Task<Void, Never>?

    /// `startAt` puts the playhead on a line once the file is open (the
    /// person page opens a meeting where they speak).
    func load(url: URL, startAt: Double? = nil, resumePlaying: Bool = false) {
        teardown()
        waveform = []
        // Fresh item, fresh state. Without this, switching recordings kept
        // the PREVIOUS recording's isPlaying (a pause glyph over a stopped
        // player — the first tap then "did nothing"), its currentTime
        // (highlighting/scrolling a segment from the wrong recording until
        // the first observer tick), and its duration (a wrong "/ total").
        isPlaying = false
        currentTime = 0
        duration = 0
        let item = AVPlayerItem(url: url)
        // Speech above 1x: keep the pitch, no chipmunk voices.
        item.audioTimePitchAlgorithm = .timeDomain
        let p = AVPlayer(playerItem: item)
        p.defaultRate = rate
        // Reaching the end must flip the button back to "play" — AVPlayer
        // stops silently, and a stale isPlaying made the next tap a no-op
        // pause instead of a replay.
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.isPlaying = false }
        }
        // AVPlayer fires the callback on the queue we pass (.main), but the
        // closure signature is `@Sendable` so we can't mutate main-isolated
        // state inline. Hop into MainActor with the captured time.
        timeObserver = p.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] t in
            let secs = t.seconds
            Task { @MainActor [weak self] in
                guard let self, !self.seeking else { return }
                self.currentTime = secs
            }
        }
        player = p
        let loaded = ObjectIdentifier(p)
        let generationAtLoad = seekGeneration
        Task { @MainActor in
            let asset = item.asset
            let dur = try? await asset.load(.duration)
            // A slower load of the PREVIOUS file must not land on this one.
            guard self.player.map(ObjectIdentifier.init) == loaded else { return }
            if let dur, dur.isValid, dur.seconds.isFinite {
                self.duration = dur.seconds
            }
            if let startAt {
                // AVPlayer can drop a seek on an item that is not ready yet,
                // leaving Play to start from 0:00 under a highlight that says
                // otherwise: wait for ready (briefly) before seeking.
                for _ in 0..<60 where item.status == .unknown {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                guard self.player.map(ObjectIdentifier.init) == loaded else { return }
                // Unless the user already played or clicked a line meanwhile.
                if self.seekGeneration == generationAtLoad, !self.isPlaying { self.move(to: startAt) }
            }
            // The same recording's file was replaced while it played: carry
            // on from where it was, after the seek above.
            if resumePlaying, self.player.map(ObjectIdentifier.init) == loaded, !self.isPlaying { self.start() }
        }
        // Background waveform extraction. The array updates SwiftUI once the
        // peaks are ready — until then the player bar shows the plain track.
        waveformTask = Task.detached(priority: .utility) { [weak self] in
            let peaks = await WaveformLoader.extractPeaks(from: url, buckets: 200)
            await self?.applyWaveform(peaks, loaded: loaded)
        }
    }

    /// Peaks for the file that is still loaded; a slower extraction of the
    /// previous file is dropped.
    @MainActor
    private func applyWaveform(_ peaks: [Float], loaded: ObjectIdentifier) {
        guard player.map(ObjectIdentifier.init) == loaded else { return }
        waveform = peaks
    }

    func play() {
        jumpCount &+= 1
        start()
    }

    private func start() {
        guard let player else { return }
        // Play from the end = replay from the start, like every other player.
        if duration > 0, currentTime >= duration - 0.05 {
            player.seek(to: .zero)
            currentTime = 0
        }
        player.play()
        player.rate = rate
        isPlaying = true
    }
    func pause() { player?.pause(); isPlaying = false }
    func toggle() { isPlaying ? pause() : play() }

    func seek(to seconds: Double) {
        jumpCount &+= 1
        move(to: seconds)
    }

    private func move(to seconds: Double) {
        guard let player else { return }
        // Exact, and reflected at once. The default tolerance can land a
        // compressed file well off the line that was clicked, and while
        // paused the highlight waited for an observer tick that a stale,
        // pre-seek tick could still overwrite.
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        seekGeneration &+= 1
        let generation = seekGeneration
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == generation else { return }
                self.seeking = false
            }
        }
        seeking = true
    }

    /// While a seek is in flight, periodic ticks still carry the old time.
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var seekGeneration = 0
    /// Counts the seeks and plays someone asked for, so the transcript goes
    /// to the playing line then. Not the ones `load` makes when the file is
    /// replaced under an open recording.
    private(set) var jumpCount = 0

    private func teardown() {
        waveformTask?.cancel()
        waveformTask = nil
        if let p = player, let obs = timeObserver { p.removeTimeObserver(obs) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        player = nil
        seeking = false
    }

    // No deinit cleanup: AVPlayer is fine to drop without removing observers
    // (the player object is what owns them). `teardown()` handles in-session
    // cleanup explicitly.
}

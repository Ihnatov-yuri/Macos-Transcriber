import AppKit
import SwiftUI

/// Player bar: play/pause, waveform with tap-to-seek, time label.
struct PlayerBar: View {
    let recording: Recording
    var startAt: Double? = nil
    @Environment(AppContainer.self) private var container

    @State private var loadedID: UUID?

    var body: some View {
        HStack(spacing: AppMetric.m) {
            TapButton {
                container.audioPlayer.toggle()
            } label: {
                // Drawn shapes, not text glyphs: U+258C/U+25B6 aren't in the
                // display font, and the fallback renders full-em black slabs.
                Group {
                    if container.audioPlayer.isPlaying {
                        HStack(spacing: 3) {
                            Rectangle().frame(width: 3, height: 12)
                            Rectangle().frame(width: 3, height: 12)
                        }
                    } else {
                        PlayTriangle()
                            .frame(width: 11, height: 12)
                    }
                }
                .foregroundStyle(AppColor.ink)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(container.audioPlayer.isPlaying
                ? String(localized: "Pause", comment: "Player button: pause playback")
                : String(localized: "Play", comment: "Player button: start playback"))
            .help("Play or pause (Space)")

            skipButton(-15)
            skipButton(15)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    waveformTrack(width: geo.size.width)
                    // Playhead line
                    Rectangle()
                        .fill(AppColor.ink)
                        .frame(width: 1)
                        .offset(x: geo.size.width * progress)
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    let frac = max(0, min(1, location.x / geo.size.width))
                    container.audioPlayer.seek(to: frac * container.audioPlayer.duration)
                }
            }
            .frame(height: 28)

            Text("\(timeStamp(container.audioPlayer.currentTime)) / \(timeStamp(container.audioPlayer.duration))")
                .uiLabel(10, color: AppColor.ink2)
                .monospacedDigit()

            TapButton {
                container.audioPlayer.cycleRate()
            } label: {
                Text(Self.rateLabel(container.audioPlayer.rate))
                    .uiLabel(10, color: container.audioPlayer.rate == 1 ? AppColor.ink2 : AppColor.accent)
                    .monospacedDigit()
                    .frame(minWidth: 34, minHeight: 28)
            }
            .help("Playback speed")
        }
        .padding(.horizontal, AppMetric.sheetPadding)
        .padding(.vertical, 10)
        .background(AppColor.baseDeep)
        .background(SpaceKey { container.audioPlayer.toggle() })
        // The file too, not only the recording: compression after Stop and a
        // mic-mode rebuild replace it under an open pane.
        .task(id: audioKey) {
            guard recording.modelContext != nil, !recording.isDeleted else { return }
            // Same recording, new file: stay where the user was.
            let same = loadedID == recording.id
            let at = same ? container.audioPlayer.currentTime : startAt
            let wasPlaying = same && container.audioPlayer.isPlaying
            loadedID = recording.id
            container.audioPlayer.load(url: URL(fileURLWithPath: recording.audioPath), startAt: at, resumePlaying: wasPlaying)
        }
        // The player is app-wide: closing or deleting the recording, or
        // leaving the Library, would take this bar away while the audio kept
        // playing with nothing on screen able to stop it.
        .onDisappear { container.audioPlayer.pause() }
    }

    private struct AudioKey: Hashable {
        let id: UUID
        let path: String
        let revision: Int
    }

    private var audioKey: AudioKey {
        let live = recording.modelContext != nil && !recording.isDeleted
        return AudioKey(id: recording.id, path: live ? recording.audioPath : "",
                        revision: container.audioRevisions[recording.id] ?? 0)
    }

    /// 200-bucket peak waveform with split-color rendering (past = accent,
    /// future = soft ink). Falls back to a plain 2 px progress bar until the
    /// peaks have been extracted.
    @ViewBuilder
    private func waveformTrack(width: CGFloat) -> some View {
        let peaks = container.audioPlayer.waveform
        if peaks.isEmpty {
            VStack {
                Spacer(minLength: 0)
                ZStack(alignment: .leading) {
                    Rectangle().fill(AppColor.hair)
                    Rectangle().fill(AppColor.accent).frame(width: width * progress)
                }
                .frame(height: 2)
                Spacer(minLength: 0)
            }
        } else {
            // Downsample to the available width (≥3 pt per bar) — 200 fixed
            // bars have a ~400 pt minimum intrinsic width and overflow the
            // track in narrow panes.
            let barCount = max(10, min(peaks.count, Int(width / 3)))
            let sampled: [Float] = (0 ..< barCount).map { i in
                peaks[Int(Double(i) * Double(peaks.count) / Double(barCount))]
            }
            HStack(alignment: .center, spacing: 1) {
                ForEach(Array(sampled.enumerated()), id: \.offset) { idx, peak in
                    let played = Double(idx) / Double(barCount) <= progress
                    Capsule()
                        .fill(played ? AppColor.accent : AppColor.ink4)
                        .frame(width: max(1, (width - CGFloat(barCount - 1)) / CGFloat(barCount)),
                               height: max(2, CGFloat(peak) * 26))
                }
            }
            .frame(maxWidth: width, alignment: .leading)
        }
    }

    /// Back or forward by `seconds`.
    private func skipButton(_ seconds: Double) -> some View {
        TapButton {
            container.audioPlayer.skip(seconds)
        } label: {
            Text(seconds < 0 ? "−\(Int(-seconds))" : "+\(Int(seconds))")
                .uiLabel(10, color: AppColor.ink2)
                .monospacedDigit()
                .frame(minWidth: 26, minHeight: 28)
        }
        .help(seconds < 0 ? String(localized: "Back \(Int(-seconds)) seconds") : String(localized: "Forward \(Int(seconds)) seconds"))
    }

    /// "1×", "1.25×", "0.75×".
    nonisolated static func rateLabel(_ rate: Float) -> String {
        let s = String(format: "%g", Double(rate))
        return "\(s)×"
    }

    /// Small solid triangle for the play state.
    nonisolated private struct PlayTriangle: Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.closeSubpath()
            return p
        }
    }

    private var progress: Double {
        guard container.audioPlayer.duration > 0 else { return 0 }
        // currentTime can briefly be the previous recording's.
        return min(1, max(0, container.audioPlayer.currentTime / container.audioPlayer.duration))
    }

    private func timeStamp(_ s: Double) -> String {
        let total = Int(s.isFinite ? s : 0)
        let h = total / 3600
        let m = (total % 3600) / 60
        let sec = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%02d:%02d", m, sec)
    }
}

/// Space plays and pauses while the player's window is in front, unless the
/// key belongs to something else: a text field, a control reached with the
/// keyboard, or a sheet. Not a `.keyboardShortcut(.space)`: that one can take
/// the space out of a text field.
struct SpaceKey: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.action = action }

    static func takes(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, responder: NSResponder?,
                      hasSheet: Bool, fullKeyboardAccess: Bool) -> Bool {
        guard keyCode == 49, !hasSheet,
              modifiers.intersection([.command, .option, .control, .shift, .function]).isEmpty else { return false }
        // The transcript's prose view is a text view too, but not one to type in.
        if let text = responder as? NSText { return !text.isEditable }
        if responder is NSControl { return false }
        return !fullKeyboardAccess || responder == nil || responder is NSWindow
    }

    final class MonitorView: NSView {
        var action: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      SpaceKey.takes(keyCode: event.keyCode, modifiers: event.modifierFlags,
                                     responder: window.firstResponder, hasSheet: window.attachedSheet != nil,
                                     fullKeyboardAccess: NSApp.isFullKeyboardAccessEnabled) else { return event }
                // Held down: one press, not a stutter.
                if !event.isARepeat { self.action() }
                return nil
            }
        }
    }
}

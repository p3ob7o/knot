import KnotCore
import SwiftUI

#if os(iOS)
    import UIKit
#endif

/// The player of a voice segment: play or pause, where it stands, and its length.
public struct AudioPlayerView: View {
    @Environment(\.knotTheme) private var theme
    let state: PlaybackState
    let length: Duration?
    let peaks: [UInt8]
    let onToggle: () -> Void
    let onSeek: (Duration) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(
        state: PlaybackState, length: Duration?, peaks: [UInt8] = [],
        onToggle: @escaping () -> Void, onSeek: @escaping (Duration) -> Void
    ) {
        self.state = state
        self.length = length
        self.peaks = peaks
        self.onToggle = onToggle
        self.onSeek = onSeek
    }

    private var isPlaying: Bool {
        if case .playing = state { return true }
        return false
    }

    private var position: (at: Duration, of: Duration) {
        switch state {
        case .empty: (.zero, length ?? .zero)
        case .paused(let at, let of), .playing(let at, let of): (at, of)
        case .ended(let of): (of, of)
        }
    }

    public var body: some View {
        let (at, of) = position
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: theme.spacing.space1))
            : AnyLayout(HStackLayout(spacing: theme.spacing.regular))
        layout {
            HStack(spacing: theme.spacing.regular) {
                playButton
                #if os(iOS) || os(macOS)
                    playbackTrack(at: at, length: of)
                #endif
            }
            time(at: at, of: of)
        }
    }

    private var playButton: some View {
        Button(action: onToggle) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .frame(minWidth: controlSize, minHeight: controlSize)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? Text("Pause", bundle: .module) : Text("Play", bundle: .module))
    }

    private func time(at: Duration, of: Duration) -> some View {
        Text(state == .empty ? ClockText.of(of) : "\(ClockText.of(at)) / \(ClockText.of(of))")
            .font(theme.type[.playerTime])
            .monospacedDigit()
            .foregroundStyle(theme.colors[.textSecondary])
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityHidden(true)
    }

    private var controlSize: CGFloat {
        #if os(macOS)
            theme.sizes.hitTargetMac
        #else
            theme.sizes.hitTarget
        #endif
    }

    #if os(iOS) || os(macOS)
        private func playbackTrack(at position: Duration, length: Duration) -> some View {
            let total = seconds(length)
            let elapsed = seconds(position)
            let progress = total > 0 ? min(max(elapsed / total, 0), 1) : 0
            return GeometryReader { geometry in
                Group {
                    if peaks.isEmpty {
                        ProgressView(value: progress)
                            .tint(theme.colors[.textPrimary])
                    } else {
                        WaveformView(
                            levels: peaks.map { Float($0) / Float(UInt8.max) }, role: .textPrimary,
                            playedFraction: progress
                        )
                        .frame(height: theme.spacing.space6)
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .gesture(
                    SpatialTapGesture().onEnded { tap in
                        seek(at: tap.location.x, width: geometry.size.width, total: total)
                    }
                )
                #if os(iOS)
                    .gesture(
                        HorizontalSeekPan { x in
                            seek(at: x, width: geometry.size.width, total: total)
                        })
                #else
                    .gesture(
                        DragGesture().onChanged { drag in
                            seek(at: drag.location.x, width: geometry.size.width, total: total)
                        })
                #endif
            }
            .frame(height: controlSize)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("recording.position")
            .accessibilityLabel(Text("Position", bundle: .module))
            .accessibilityValue(
                Text(state == .empty ? ClockText.of(length) : "\(ClockText.of(position)) / \(ClockText.of(length))")
            )
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: seek(to: elapsed + 5, total: total)
                case .decrement: seek(to: elapsed - 5, total: total)
                @unknown default: break
                }
            }
            #if os(macOS)
                .focusable()
                .onKeyPress(.leftArrow) {
                    seek(to: elapsed - 5, total: total)
                    return .handled
                }
                .onKeyPress(.rightArrow) {
                    seek(to: elapsed + 5, total: total)
                    return .handled
                }
            #endif
        }

        private func seek(to seconds: Double, total: Double) {
            guard total > 0 else { return }
            onSeek(.seconds(min(max(seconds, 0), total)))
        }

        private func seek(at x: CGFloat, width: CGFloat, total: Double) {
            guard total > 0, width > 0 else { return }
            let fraction = min(max(x / width, 0), 1)
            onSeek(.seconds(total * fraction))
        }
    #endif

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

#if os(iOS)
    /// A vertical gesture belongs to the note's scroll view from the start.
    private struct HorizontalSeekPan: UIGestureRecognizerRepresentable {
        let seek: (CGFloat) -> Void

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let pan = UIPanGestureRecognizer()
            pan.delegate = context.coordinator
            return pan
        }

        func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
            if recognizer.state == .ended { seek(context.converter.localLocation.x) }
        }

        final class Coordinator: NSObject, UIGestureRecognizerDelegate {
            func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
                guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
                let motion = pan.velocity(in: pan.view)
                return abs(motion.x) > abs(motion.y)
            }
        }
    }
#endif

import ActivityKit
import AppIntents
import CodaLiveActivity
import SwiftUI
import UIKit
import WidgetKit

/// Shorthand for the state the app pushes (see CodaLyricsActivityAttributes).
typealias LyricsState = CodaLyricsActivityAttributes.ContentState

/// The lyrics Live Activity: the current lyric line in the Dynamic Island and
/// on the lock screen, with line progress, interlude countdown, duet colors,
/// artwork-tinted colors and (iOS 17+) transport buttons.
///
/// Layout principle: lyrics first. The current line is the largest text,
/// title / artist are secondary, the next line is dimmed, and the controls sit
/// in one compact row with the remaining time.
///
/// The app only pushes an update when the lyric line, track, play state or a
/// setting changes; everything that moves between updates (line progress, song
/// ring, remaining time, interlude countdown) is driven by timer-based SwiftUI
/// views (`ProgressView(timerInterval:)`, `Text(_:style: .timer)`).
struct CodaLyricsLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CodaLyricsActivityAttributes.self) { context in
            // Lock screen / notification banner.
            LockScreenLyricsView(state: context.state)
                .activityBackgroundTint(LiveLyricsPalette.background(context.state.tint))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            let accent = LiveLyricsPalette.accent(state.tint)
            return DynamicIsland {
                // Expanded (long press). Top row: artwork + title / artist
                // flanking the camera, then lyrics and the control row.
                DynamicIslandExpandedRegion(.leading) {
                    ArtworkView(data: state.artwork, size: 46, cornerRadius: 10)
                        .padding(.leading, 6)
                        .padding(.top, 2)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    // Small accent waveform: "now playing" marker, dimmed when paused.
                    Image(systemName: "waveform")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(state.isPlaying ? accent : Color.white.opacity(0.35))
                        .padding(.trailing, 8)
                        .padding(.top, 6)
                }
                DynamicIslandExpandedRegion(.center) {
                    TitleBlock(state: state, titleSize: 15)
                        .padding(.top, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        LyricsBlock(state: state, accent: accent, style: .island)
                        ControlRow(state: state, accent: accent)
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
                }
            } compactLeading: {
                // Compact (default): artwork left of the camera...
                ArtworkView(data: state.artwork, size: 24, cornerRadius: 7)
                    .padding(.leading, 2)
            } compactTrailing: {
                // ...and the current line (or countdown / state) on the right.
                CompactTrailingView(state: state, accent: accent)
            } minimal: {
                // Minimal (sharing the island with another activity):
                // artwork inside a song progress ring.
                MinimalView(state: state, accent: accent)
            }
            .keylineTint(accent)
        }
    }
}

// MARK: - Lock screen

/// Lock-screen banner: same hierarchy as the expanded island, one size larger.
private struct LockScreenLyricsView: View {
    let state: LyricsState

    var body: some View {
        let accent = LiveLyricsPalette.accent(state.tint)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ArtworkView(data: state.artwork, size: 44, cornerRadius: 10)
                TitleBlock(state: state, titleSize: 15)
                Spacer(minLength: 0)
                Image(systemName: "waveform")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(state.isPlaying ? accent : Color.white.opacity(0.35))
            }
            LyricsBlock(state: state, accent: accent, style: .lockScreen)
            ControlRow(state: state, accent: accent)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
    }
}

// MARK: - Text blocks

/// Song title over artist, both single-line.
private struct TitleBlock: View {
    let state: LyricsState
    let titleSize: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(state.title)
                .font(.system(size: titleSize, weight: .semibold))
                .foregroundStyle(Color.white)
                .lineLimit(1)
            Text(state.artist)
                .font(.system(size: titleSize - 2))
                .foregroundStyle(Color.white.opacity(0.55))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Type sizes of the lyric block per surface.
private enum LyricsStyle {
    /// Expanded Dynamic Island.
    case island
    /// Lock-screen banner (one step larger).
    case lockScreen

    /// Current line: rounded bold, the biggest text on the surface.
    var lineFont: Font {
        .system(size: self == .island ? 19 : 22, weight: .bold, design: .rounded)
    }
    /// Translation under the current line.
    var translationFont: Font { .system(size: self == .island ? 13 : 14, weight: .medium) }
    /// Dimmed next line under the progress bar.
    var nextFont: Font { .system(size: self == .island ? 13 : 14, weight: .medium) }
}

/// Current line (+ translation), a thin line-progress bar, then the dimmed
/// next line. During an interlude a countdown to the next line; without
/// lyrics a "no synced lyrics" note over the song progress.
private struct LyricsBlock: View {
    let state: LyricsState
    let accent: Color
    let style: LyricsStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if state.isPlaying, let interludeEnd = state.interludeEnd {
                // Instrumental gap: "♪ 间奏 0:08" counting down to the next line.
                HStack(spacing: 8) {
                    Image(systemName: "music.note")
                        .foregroundStyle(accent)
                    Text("间奏")
                        .foregroundStyle(Color.white)
                    Text(interludeEnd, style: .timer)
                        .monospacedDigit()
                        .foregroundStyle(accent)
                        .frame(maxWidth: 70, alignment: .leading)
                }
                .font(style.lineFont)
                if let next = state.nextLine {
                    Text(next)
                        .font(style.nextFont)
                        .foregroundStyle(Color.white.opacity(0.45))
                        .lineLimit(1)
                }
            } else if let line = state.line {
                Text(line)
                    .font(style.lineFont)
                    // Duet: each singer gets its own color.
                    .foregroundStyle(LiveLyricsPalette.voice(state.voice))
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true)
                if let translation = state.translation {
                    Text(translation)
                        .font(style.translationFont)
                        .foregroundStyle(Color.white.opacity(0.7))
                        .lineLimit(1)
                }
                LineProgressBar(state: state, accent: accent)
                    .padding(.vertical, 2)
                if let next = state.nextLine {
                    Text(next)
                        .font(style.nextFont)
                        .foregroundStyle(Color.white.opacity(0.4))
                        .lineLimit(1)
                }
            } else {
                // No synced line (no lyrics, pure music, intro/outro).
                Text(state.isPlaying ? "暂无滚动歌词" : "已暂停")
                    .font(style.translationFont)
                    .foregroundStyle(Color.white.opacity(0.6))
                SongProgressBar(state: state, accent: accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Progress

/// Thin karaoke-style bar under the current line that fills over the line's
/// duration on its own; frozen at `lineFraction` while paused, because a
/// timer-driven bar cannot pause. Scaled down vertically to a hairline.
private struct LineProgressBar: View {
    let state: LyricsState
    let accent: Color

    var body: some View {
        Group {
            if state.isPlaying, let start = state.lineStart, let end = state.lineEnd, end > start {
                ProgressView(timerInterval: start...end, countsDown: false,
                             label: { EmptyView() }, currentValueLabel: { EmptyView() })
            } else {
                ProgressView(value: min(max(state.lineFraction, 0), 1))
            }
        }
        .progressViewStyle(.linear)
        .tint(accent)
        .scaleEffect(x: 1, y: 0.6, anchor: .center)
    }
}

/// Whole-song progress bar, used when there is no lyric line to follow.
private struct SongProgressBar: View {
    let state: LyricsState
    let accent: Color

    var body: some View {
        Group {
            if state.isPlaying, state.songEnd > state.songStart {
                ProgressView(timerInterval: state.songStart...state.songEnd, countsDown: false,
                             label: { EmptyView() }, currentValueLabel: { EmptyView() })
            } else {
                ProgressView(value: min(max(state.songFraction, 0), 1))
            }
        }
        .progressViewStyle(.linear)
        .tint(accent)
        .scaleEffect(x: 1, y: 0.6, anchor: .center)
    }
}

/// "-2:43": time left in the song; counts down by itself while playing,
/// computed once from `songFraction` while paused.
private struct RemainingTimeText: View {
    let state: LyricsState

    var body: some View {
        HStack(spacing: 0) {
            Text("-")
            if state.isPlaying {
                Text(state.songEnd, style: .timer)
            } else {
                Text(Self.format(state.songEnd.timeIntervalSince(state.songStart) * (1 - state.songFraction)))
            }
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .foregroundStyle(Color.white.opacity(0.55))
        .frame(width: 48, alignment: .trailing)
    }

    /// Seconds as m:ss.
    private static func format(_ seconds: TimeInterval) -> String {
        let total = max(Int(seconds.rounded()), 0)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Controls

/// One row: like on the left, previous / play-pause / next centered, the
/// remaining time on the right. Buttons need iOS 17 (App Intents) and the
/// "lyrics + controls" setting; otherwise only the remaining time is shown.
private struct ControlRow: View {
    let state: LyricsState
    let accent: Color

    var body: some View {
        if #available(iOS 17.0, *) {
            if state.showsControls {
                HStack(spacing: 0) {
                    LikeButton(state: state, accent: accent)
                        .frame(width: 48, alignment: .leading)
                    Spacer(minLength: 0)
                    HStack(spacing: 26) {
                        controlButton("previous", symbol: "backward.fill", size: 18)
                        PlayPauseButton(state: state)
                        controlButton("next", symbol: "forward.fill", size: 18)
                    }
                    Spacer(minLength: 0)
                    RemainingTimeText(state: state)
                }
            } else {
                timeOnly
            }
        } else {
            timeOnly
        }
    }

    /// Remaining time alone, right-aligned (no buttons).
    private var timeOnly: some View {
        HStack {
            Spacer(minLength: 0)
            RemainingTimeText(state: state)
        }
    }

    /// A plain glyph button sending `command` (a `LiveLyricsCommand` raw value).
    @available(iOS 17.0, *)
    private func controlButton(_ command: String, symbol: String, size: CGFloat) -> some View {
        Button(intent: LiveLyricsControlIntent(command: command)) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 36, height: 36)
        }
        .buttonStyle(.plain)
    }
}

/// The emphasized middle button: play / pause on a translucent circle.
@available(iOS 17.0, *)
private struct PlayPauseButton: View {
    let state: LyricsState

    var body: some View {
        Button(intent: LiveLyricsControlIntent(command: "playPause")) {
            Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Color.white)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.white.opacity(0.16)))
        }
        .buttonStyle(.plain)
    }
}

/// Heart toggling the liked state; filled in the accent color when liked.
@available(iOS 17.0, *)
private struct LikeButton: View {
    let state: LyricsState
    let accent: Color

    var body: some View {
        Button(intent: LiveLyricsControlIntent(command: "like")) {
            Image(systemName: state.isLiked ? "heart.fill" : "heart")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(state.isLiked ? accent : Color.white.opacity(0.75))
                .frame(width: 36, height: 36)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Compact / minimal

/// Right side of the compact island: the current line (auto-shrunk to fit),
/// the interlude countdown, or a pause / waveform glyph.
private struct CompactTrailingView: View {
    let state: LyricsState
    let accent: Color

    var body: some View {
        if !state.isPlaying {
            Image(systemName: "pause.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.7))
        } else if let interludeEnd = state.interludeEnd {
            Text(interludeEnd, style: .timer)
                .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(accent)
                .multilineTextAlignment(.trailing)
                .frame(width: 40)
        } else if let line = state.line {
            Text(line)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(LiveLyricsPalette.voice(state.voice))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: 120, alignment: .trailing)
                .padding(.trailing, 2)
        } else {
            Image(systemName: "waveform")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(accent)
        }
    }
}

/// Minimal island: artwork inside a thin ring showing song progress.
private struct MinimalView: View {
    let state: LyricsState
    let accent: Color

    var body: some View {
        ZStack {
            Group {
                if state.isPlaying, state.songEnd > state.songStart {
                    ProgressView(timerInterval: state.songStart...state.songEnd, countsDown: false,
                                 label: { EmptyView() }, currentValueLabel: { EmptyView() })
                } else {
                    ProgressView(value: min(max(state.songFraction, 0), 1))
                }
            }
            .progressViewStyle(.circular)
            .tint(accent)
            ArtworkView(data: state.artwork, size: 16, cornerRadius: 8)
        }
    }
}

// MARK: - Artwork

/// Album art thumbnail, or a neutral translucent placeholder with a note.
private struct ArtworkView: View {
    let data: Data?
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color.white.opacity(0.12)
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.7))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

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
/// The app only pushes an update when the lyric line, the track, play state or
/// a setting changes; everything that moves between updates (line progress,
/// song ring, interlude countdown) is driven by timer-based SwiftUI views
/// (`ProgressView(timerInterval:)`, `Text(_:style: .timer)`).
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
                // Expanded (long press): artwork | title + artist | like,
                // then lyrics and controls across the bottom.
                DynamicIslandExpandedRegion(.leading) {
                    ArtworkView(data: state.artwork, size: 48, cornerRadius: 11, accent: accent)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    LikeView(state: state, accent: accent)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                        Text(state.artist)
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.6))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        LyricsBlock(state: state, accent: accent, prominent: false)
                        if state.showsControls {
                            TransportControls(state: state)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                // Compact (default): artwork on the left of the camera...
                ArtworkView(data: state.artwork, size: 22, cornerRadius: 6, accent: accent)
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

/// Lock-screen banner: header row, two-line lyric block, optional controls.
private struct LockScreenLyricsView: View {
    let state: LyricsState

    var body: some View {
        let accent = LiveLyricsPalette.accent(state.tint)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ArtworkView(data: state.artwork, size: 44, cornerRadius: 10, accent: accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                    Text(state.artist)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.6))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                LikeView(state: state, accent: accent)
            }
            LyricsBlock(state: state, accent: accent, prominent: true)
            if state.showsControls {
                TransportControls(state: state)
            }
        }
        .padding(16)
    }
}

// MARK: - Lyrics

/// Current line + line progress + translation + next line; during an
/// interlude a countdown to the next line; without lyrics the song progress.
/// `prominent` selects the larger lock-screen type sizes.
private struct LyricsBlock: View {
    let state: LyricsState
    let accent: Color
    let prominent: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: prominent ? 6 : 4) {
            if state.isPlaying, let interludeEnd = state.interludeEnd {
                // Instrumental gap: "♪ 间奏 0:08" counting down to the next line.
                HStack(spacing: 6) {
                    Image(systemName: "music.note")
                        .foregroundStyle(accent)
                    Text("间奏")
                        .foregroundStyle(Color.white)
                    Text(interludeEnd, style: .timer)
                        .monospacedDigit()
                        .foregroundStyle(accent)
                        .frame(maxWidth: 64, alignment: .leading)
                }
                .font(prominent ? .headline : .subheadline.weight(.semibold))
                if let next = state.nextLine {
                    Text("下一句：\(next)")
                        .font(prominent ? .subheadline : .caption)
                        .foregroundStyle(Color.white.opacity(0.6))
                        .lineLimit(1)
                }
            } else if let line = state.line {
                Text(line)
                    .font(prominent ? .title3.weight(.semibold) : .headline)
                    // Duet: each singer gets its own color.
                    .foregroundStyle(LiveLyricsPalette.voice(state.voice))
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                LineProgressBar(state: state, accent: accent)
                if let translation = state.translation {
                    Text(translation)
                        .font(prominent ? .subheadline : .caption)
                        .foregroundStyle(Color.white.opacity(0.7))
                        .lineLimit(1)
                }
                if let next = state.nextLine {
                    Text(next)
                        .font(prominent ? .footnote : .caption2)
                        .foregroundStyle(Color.white.opacity(0.45))
                        .lineLimit(1)
                }
            } else {
                // No synced line (no lyrics, pure music, intro/outro).
                Text(state.isPlaying ? "♪ 暂无滚动歌词" : "已暂停")
                    .font(prominent ? .headline : .subheadline)
                    .foregroundStyle(Color.white.opacity(0.8))
                SongProgressBar(state: state, accent: accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A karaoke-style bar under the current line that fills over the line's
/// duration on its own; frozen at `lineFraction` while paused, because a
/// timer-driven bar cannot pause.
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
                .foregroundStyle(accent)
        } else if let interludeEnd = state.interludeEnd {
            Text(interludeEnd, style: .timer)
                .monospacedDigit()
                .font(.caption2.weight(.semibold))
                .foregroundStyle(accent)
                .multilineTextAlignment(.trailing)
                .frame(width: 40)
        } else if let line = state.line {
            Text(line)
                .font(.caption2.weight(.medium))
                .foregroundStyle(LiveLyricsPalette.voice(state.voice))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: 110, alignment: .trailing)
        } else {
            Image(systemName: "waveform")
                .foregroundStyle(accent)
        }
    }
}

/// Minimal island: artwork inside a ring showing song progress.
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
            ArtworkView(data: state.artwork, size: 14, cornerRadius: 7, accent: accent)
        }
    }
}

// MARK: - Shared pieces

/// Album art thumbnail, or a music-note placeholder in the accent color.
private struct ArtworkView: View {
    let data: Data?
    let size: CGFloat
    let cornerRadius: CGFloat
    let accent: Color

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    accent.opacity(0.3)
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.45, weight: .semibold))
                        .foregroundStyle(accent)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// Like control: a tappable heart on iOS 17 with controls enabled, otherwise
/// a static filled heart when the song is liked (nothing when it is not).
private struct LikeView: View {
    let state: LyricsState
    let accent: Color

    var body: some View {
        if #available(iOS 17.0, *) {
            if state.showsControls {
                Button(intent: LiveLyricsControlIntent(command: "like")) {
                    Image(systemName: state.isLiked ? "heart.fill" : "heart")
                        .font(.title3)
                        .foregroundStyle(state.isLiked ? accent : Color.white.opacity(0.8))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
            } else {
                likedBadge
            }
        } else {
            likedBadge
        }
    }

    /// Static filled heart, shown only for liked songs.
    @ViewBuilder private var likedBadge: some View {
        if state.isLiked {
            Image(systemName: "heart.fill")
                .font(.title3)
                .foregroundStyle(accent)
        }
    }
}

/// Previous / play-pause / next. Live Activity buttons need iOS 17
/// (App Intents); on iOS 16 nothing is drawn.
private struct TransportControls: View {
    let state: LyricsState

    var body: some View {
        if #available(iOS 17.0, *) {
            HStack(spacing: 0) {
                control("previous", symbol: "backward.fill")
                control("playPause", symbol: state.isPlaying ? "pause.fill" : "play.fill")
                control("next", symbol: "forward.fill")
            }
        }
    }

    /// One button sending `command` (a `LiveLyricsCommand` raw value) to the app.
    @available(iOS 17.0, *)
    private func control(_ command: String, symbol: String) -> some View {
        Button(intent: LiveLyricsControlIntent(command: command)) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.plain)
    }
}

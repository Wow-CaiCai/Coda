// Shared between the app (CodaCore, which starts and updates the activity)
// and the CodaLyricsWidget extension (which renders it). Both sides must see
// the exact same type, so it lives in its own tiny package library instead of
// being duplicated.
#if os(iOS)
import ActivityKit
import Foundation

/// The Live Activity that shows synced lyrics in the Dynamic Island and on the
/// lock screen while Coda plays.
///
/// There are no static attributes: one activity lives across track changes
/// (an activity cannot be started while the app is in the background, so it is
/// never restarted per song). Everything that changes lives in `ContentState`.
@available(iOS 16.1, *)
public struct CodaLyricsActivityAttributes: ActivityAttributes {
    /// Everything the widget draws. ActivityKit caps attributes + state at
    /// 4 KB of encoded JSON, so the app truncates text and keeps the artwork
    /// thumbnail tiny (see `LiveLyricsActivityController.fitted(_:)`).
    public struct ContentState: Codable, Hashable {
        /// Song title.
        public var title: String
        /// Artist names joined for display.
        public var artist: String
        /// The lyric line being sung now; nil when there is no synced lyric
        /// (no lyrics, pure music, before the first line or after the last).
        public var line: String?
        /// Translation of `line`, only when the user enabled translations and
        /// the lyric has one.
        public var translation: String?
        /// The upcoming lyric line, shown dimmed under the current one and as
        /// the preview during an interlude.
        public var nextLine: String?
        /// Who sings `line`, for duet coloring: 0 = main voice,
        /// 1 = second voice (agent drawn on the opposite side), 2 = group.
        public var voice: Int
        /// Wall-clock start of `line`; drives the self-advancing line
        /// progress bar so the widget needs no per-frame updates. Nil without a line.
        public var lineStart: Date?
        /// Wall-clock end of `line` (its authored duration, or the next
        /// line's start).
        public var lineEnd: Date?
        /// Set during an instrumental gap (intro or between lines): the
        /// wall-clock time the next line starts, shown as a countdown.
        public var interludeEnd: Date?
        /// Wall-clock time the song would have started at playback rate 1;
        /// with `songEnd` it drives the minimal-view progress ring.
        public var songStart: Date
        /// Wall-clock time the song ends.
        public var songEnd: Date
        /// Whether audio is playing. When false the widget shows static
        /// progress (`songFraction` / `lineFraction`) instead of timers,
        /// since a timer-driven bar cannot pause.
        public var isPlaying: Bool
        /// Song progress 0...1, used while paused.
        public var songFraction: Double
        /// Current-line progress 0...1, used while paused.
        public var lineFraction: Double
        /// Whether the current track is in the user's liked songs.
        public var isLiked: Bool
        /// Whether to draw the previous / play-pause / next / like buttons
        /// (user setting "lyrics + controls"; buttons need iOS 17).
        public var showsControls: Bool
        /// Small JPEG thumbnail of the album art (about 64 px, under ~1.5 KB);
        /// nil until it is loaded or when it would exceed the size cap.
        public var artwork: Data?
        /// Dominant artwork color as 0xRRGGBB; nil falls back to the default
        /// palette. The widget darkens it for backgrounds and lightens it for accents.
        public var tint: UInt32?

        public init(
            title: String, artist: String, line: String?, translation: String?, nextLine: String?,
            voice: Int, lineStart: Date?, lineEnd: Date?, interludeEnd: Date?,
            songStart: Date, songEnd: Date, isPlaying: Bool, songFraction: Double, lineFraction: Double,
            isLiked: Bool, showsControls: Bool, artwork: Data?, tint: UInt32?
        ) {
            self.title = title
            self.artist = artist
            self.line = line
            self.translation = translation
            self.nextLine = nextLine
            self.voice = voice
            self.lineStart = lineStart
            self.lineEnd = lineEnd
            self.interludeEnd = interludeEnd
            self.songStart = songStart
            self.songEnd = songEnd
            self.isPlaying = isPlaying
            self.songFraction = songFraction
            self.lineFraction = lineFraction
            self.isLiked = isLiked
            self.showsControls = showsControls
            self.artwork = artwork
            self.tint = tint
        }
    }

    public init() {}
}

/// Commands the Live Activity buttons send back to the app.
///
/// The button intent carries the raw value as a plain string so the intent
/// file (compiled into both the app and the widget) does not need this module;
/// CodaCore parses it back with `init(rawValue:)`.
public enum LiveLyricsCommand: String, Sendable {
    /// Toggle play / pause.
    case playPause
    /// Skip to the next track.
    case next
    /// Go to the previous track.
    case previous
    /// Toggle the current track's liked state.
    case like
}
#endif

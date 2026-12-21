import Foundation

#if os(iOS)
import Darwin
import UIKit

/// One sample of the system's Now Playing item. Position is anchored to
/// MediaRemote's own capture timestamp so it can be extrapolated between
/// samples instead of drifting by the time a callback took to arrive.
struct SystemNowPlayingSnapshot {
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var elapsedAtAnchor: TimeInterval
    var rate: Double
    var anchorTime: Date?
    var deliveredAt: Date
    var identity: String
    var artwork: UIImage?

    var isPlaying: Bool { rate > 0.01 }

    /// Playback position at `date`, extrapolated from the capture timestamp.
    func elapsed(at date: Date) -> TimeInterval {
        let anchor = anchorTime ?? deliveredAt
        let value = elapsedAtAnchor + rate * date.timeIntervalSince(anchor)
        if duration > 0 { return min(max(0, value), duration) }
        return max(0, value)
    }
}

extension Track {
    /// A synthetic track standing for the system's Now Playing item. It has no
    /// platform song, so Coda can display it in the player and drive its
    /// lyric timeline without adding it to a music platform's catalog.
    init(systemTitle: String, artist: String, album: String, durationMS: Int, id: Int) {
        self.id = id
        self.name = systemTitle
        self.platformSong = nil
        self.artists = artist.isEmpty ? [] : [ArtistRef(id: 0, name: artist)]
        self.album = AlbumRef(id: 0, name: album, picUrl: nil)
        self.durationMS = durationMS
        self.alias = []
        self.transNames = []
        self.fee = 0
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = false
        self.embeddedPrivilege = nil
    }
}

/// Reads the system's "Now Playing" item (for example Spotify playing in the
/// background) through the private MediaRemote framework. It only reads
/// metadata and the playback clock for the player's mirrored system-playback
/// mode; Coda's own audio playback is not involved.
@MainActor
final class SystemNowPlayingMonitor {
    private typealias GetNowPlayingInfoFn = @convention(c) (DispatchQueue, @escaping ([String: Any]) -> Void) -> Void

    /// Called on the main actor after every sample; `nil` when the system has
    /// no Now Playing item.
    var onUpdate: ((SystemNowPlayingSnapshot?) -> Void)?

    private let getNowPlayingInfo: GetNowPlayingInfoFn?
    private var timer: Timer?
    private var running = false
    private var artworkKey = ""
    private var artwork: UIImage?

    init() {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        if let handle = dlopen(path, RTLD_NOW),
           let symbol = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") {
            getNowPlayingInfo = unsafeBitCast(symbol, to: GetNowPlayingInfoFn.self)
        } else {
            getNowPlayingInfo = nil
        }
    }

    func start() {
        guard getNowPlayingInfo != nil else { return }
        if running { fetch(); return }
        running = true
        fetch()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.fetch() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        running = false
        timer?.invalidate()
        timer = nil
    }

    /// Asks for a fresh sample now, for example right after sending a command.
    func refresh() {
        fetch()
    }

    private func fetch() {
        guard let getNowPlayingInfo else { return }
        getNowPlayingInfo(DispatchQueue.main) { [weak self] info in
            Task { @MainActor [weak self] in
                self?.apply(info, at: Date())
            }
        }
    }

    private func apply(_ info: [String: Any], at now: Date) {
        guard !info.isEmpty else {
            artworkKey = ""
            artwork = nil
            onUpdate?(nil)
            return
        }
        let title = info["kMRMediaRemoteNowPlayingInfoTitle"] as? String ?? ""
        let artist = info["kMRMediaRemoteNowPlayingInfoArtist"] as? String ?? ""
        let album = info["kMRMediaRemoteNowPlayingInfoAlbum"] as? String ?? ""
        let duration = max(0, Self.number(info["kMRMediaRemoteNowPlayingInfoDuration"]))
        let elapsed = max(0, Self.number(info["kMRMediaRemoteNowPlayingInfoElapsedTime"]))
        let rate = Self.number(info["kMRMediaRemoteNowPlayingInfoPlaybackRate"])
        let anchorTime = Self.dateValue(info["kMRMediaRemoteNowPlayingInfoTimestamp"])

        let contentIdentifier = info["kMRMediaRemoteNowPlayingInfoContentItemIdentifier"] as? String
            ?? info["kMRMediaRemoteNowPlayingInfoExternalContentIdentifier"] as? String
        let identity: String
        if let contentIdentifier, !contentIdentifier.isEmpty {
            identity = contentIdentifier
        } else if let unique = info["kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] {
            identity = "uid:\(unique)"
        } else {
            identity = "\(title)|\(artist)|\(Int(duration.rounded()))"
        }

        let currentArtwork: UIImage?
        if let data = info["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data {
            let identifier = info["kMRMediaRemoteNowPlayingInfoArtworkIdentifier"] as? String ?? ""
            let key = identifier.isEmpty ? "\(data.count)" : identifier
            if key != artworkKey {
                artworkKey = key
                artwork = UIImage(data: data)
            }
            currentArtwork = artwork
        } else {
            artworkKey = ""
            artwork = nil
            currentArtwork = nil
        }

        onUpdate?(SystemNowPlayingSnapshot(
            title: title, artist: artist, album: album, duration: duration,
            elapsedAtAnchor: elapsed, rate: rate, anchorTime: anchorTime, deliveredAt: now,
            identity: identity, artwork: currentArtwork
        ))
    }

    private static func number(_ value: Any?) -> Double {
        if let number = value as? NSNumber { return number.doubleValue }
        if let value = value as? Double { return value }
        return 0
    }

    /// `kMRMediaRemoteNowPlayingInfoTimestamp` is an NSDate (sometimes a string).
    private static func dateValue(_ value: Any?) -> Date? {
        if let date = value as? Date { return date }
        if let number = value as? NSNumber { return Date(timeIntervalSince1970: number.doubleValue) }
        guard let text = value as? String, !text.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        if let date = formatter.date(from: text) { return date }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: text)
    }
}

/// Sends transport commands to the system's Now Playing app (for example
/// Spotify) so the mirrored player controls keep working. Like the reader
/// above, this uses the private MediaRemote framework.
enum SystemMediaRemote {
    enum Command: Int32 {
        case play = 0
        case pause = 1
        case nextTrack = 4
        case previousTrack = 5
    }

    private typealias SendCommandFn = @convention(c) (Int32, UnsafeMutableRawPointer?) -> Bool
    private typealias SetElapsedTimeFn = @convention(c) (Double) -> Void

    private static let handle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)
    private static let sendCommand: SendCommandFn? = {
        guard let handle, let symbol = dlsym(handle, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(symbol, to: SendCommandFn.self)
    }()
    private static let setElapsed: SetElapsedTimeFn? = {
        guard let handle, let symbol = dlsym(handle, "MRMediaRemoteSetElapsedTime") else { return nil }
        return unsafeBitCast(symbol, to: SetElapsedTimeFn.self)
    }()

    @discardableResult
    static func send(_ command: Command) -> Bool {
        sendCommand?(command.rawValue, nil) ?? false
    }

    static func setElapsedTime(_ seconds: TimeInterval) {
        setElapsed?(max(0, seconds))
    }
}
#endif

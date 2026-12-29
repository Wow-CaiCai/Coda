import Combine
import SwiftUI

enum AudioQuality: String, CaseIterable, Identifiable, Codable {
    case standard
    case higher
    case exhigh
    case lossless
    case hires
    case jyeffect
    case sky
    case jymaster

    var id: String { rawValue }

    /// The one name every platform's tier is shown by. A platform's own
    /// product name (超清母带, 蝰蛇全景声…) is only added beside it, through
    /// `brandName(_:)`, so one platform's brand never names another's file.
    var displayName: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "高品质")
        case .lossless: return String(localized: "无损")
        case .hires: return "Hi-Res"
        case .jyeffect: return String(localized: "高清臻音")
        case .sky: return String(localized: "全景声")
        case .jymaster: return String(localized: "母带")
        }
    }

    /// The platform's own name for a tier the unified name covers for
    /// several different products; nil where the unified name is enough.
    func brandName(_ provider: MusicProvider) -> String? {
        switch (provider, self) {
        case (.netease, .jymaster): return String(localized: "超清母带")
        case (.netease, .sky): return String(localized: "沉浸环绕声")
        case (.kugou, .jymaster): return String(localized: "蝰蛇超清")
        case (.kugou, .sky): return String(localized: "蝰蛇全景声")
        default: return nil
        }
    }

    static let playbackChoices: [AudioQuality] = [.standard, .exhigh, .lossless, .hires]

    var normalizedPlaybackChoice: AudioQuality {
        switch self {
        case .standard: return .standard
        case .higher, .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires, .jyeffect, .sky, .jymaster: return .hires
        }
    }
}

/// Downloads come from custom sources, which offer the LX tiers.
enum DownloadQuality: String, CaseIterable, Identifiable {
    case followPlayback
    case standard
    case higher
    case exhigh
    case lossless
    case hires
    case master

    var id: String { rawValue }

    /// Nil follows the playback preference.
    var fixedQuality: AudioQuality? {
        switch self {
        case .followPlayback: return nil
        case .standard: return .standard
        case .higher: return .higher
        case .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires: return .hires
        case .master: return .jymaster
        }
    }

    var displayName: String {
        fixedQuality.map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "跟随播放音质")
    }

    static var fixedChoices: [DownloadQuality] { allCases.filter { $0 != .followPlayback } }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case auto, light, dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return String(localized: "跟随系统")
        case .light: return String(localized: "浅色")
        case .dark: return String(localized: "深色")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .auto: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// What to show above Japanese lyrics.
enum LyricsAnnotation: String, CaseIterable, Identifiable {
    case off
    case romaji
    case furigana

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return String(localized: "关闭")
        case .romaji: return String(localized: "罗马音")
        case .furigana: return String(localized: "汉字读音")
        }
    }
}

/// Where playback looks for a stream once nothing local plays.
enum PlaybackSourceMode: String, CaseIterable, Identifiable, Sendable {
    /// The platforms' own interfaces and the custom sources, asked at once.
    case auto
    /// Only the platforms' own interfaces.
    case official
    /// Only the imported custom sources.
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return String(localized: "自动")
        case .official: return String(localized: "官方")
        case .custom: return String(localized: "自定义")
        }
    }

    var summary: String {
        switch self {
        case .auto: return String(localized: "自动在官方与自定义音源中优选。")
        case .official: return String(localized: "仅使用官方平台音源。")
        case .custom: return String(localized: "仅使用自定义音源，不请求官方接口。")
        }
    }

    var usesOfficial: Bool { self != .custom }
    var usesCustom: Bool { self != .official }
}

/// One stop on the expected-quality slider. Spatial audio is a separate
/// switch, since it is a different mix rather than a higher tier.
enum PlaybackQualityLevel: String, CaseIterable, Identifiable, Sendable {
    case standard, higher, exhigh, lossless, hires, master, highest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "高品质")
        case .lossless: return String(localized: "无损")
        case .hires: return String(localized: "Hi-Res")
        case .master: return String(localized: "母带")
        case .highest: return String(localized: "最高")
        }
    }

    /// What the stop asks for, for the label under the slider.
    var detail: String {
        switch self {
        case .standard: return String(localized: "128 kbps")
        case .higher: return String(localized: "192 kbps")
        case .exhigh: return String(localized: "320 kbps")
        case .lossless: return String(localized: "16 bit / 44.1 kHz")
        case .hires: return String(localized: "24 bit 及以上")
        case .master: return String(localized: "母带音质，没有时取最好的一档")
        case .highest: return String(localized: "取能播放的最高一档")
        }
    }

    /// The fixed tier, or nil for "always the highest".
    var quality: AudioQuality? {
        switch self {
        case .standard: return .standard
        case .higher: return .higher
        case .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires: return .hires
        case .master: return .jymaster
        case .highest: return nil
        }
    }

    init(quality: AudioQuality, alwaysHighest: Bool) {
        if alwaysHighest { self = .highest; return }
        switch quality {
        case .standard: self = .standard
        case .higher: self = .higher
        case .exhigh: self = .exhigh
        case .lossless: self = .lossless
        case .hires, .jyeffect, .sky: self = .hires
        case .jymaster: self = .master
        }
    }
}

@MainActor
final class SettingsManager: ObservableObject {
    static let shared = SettingsManager()

    /// Internal rather than private: `AudioCache` reads its own limit straight
    /// from `UserDefaults` before any settings object exists, and must spell
    /// the key the same way.
    enum Keys {
        static let quality = "settings.audioQuality"
        static let highestQuality = "settings.alwaysHighestAudioQuality"
        static let preferSpatialAudio = "settings.preferSpatialAudio"
        static let autoPreferSource = "settings.autoPreferSource"  // replaced by `sourceMode`
        static let sourceMode = "settings.playbackSourceMode"
        static let preferTrackOwnPlatform = "settings.preferTrackOwnPlatform"
        static let audioSourceOrder = "settings.audioSourceOrder"
        static let disabledAudioPlatforms = "settings.disabledAudioPlatforms"
        static let lyricsSourceOrder = "settings.lyricsSourceOrder"
        static let disabledLyricsSources = "settings.disabledLyricsSources"
        static let wifiQuality = "settings.wifiPlaybackQuality"
        static let cellularQuality = "settings.cellularPlaybackQuality"
        static let downloadQuality = "settings.downloadQuality"
        static let autoScanLocalMusic = "settings.autoScanLocalMusic"
        static let appearance = "settings.appearance"
        static let showTranslation = "settings.showLyricsTranslation"
        static let showRomaji = "settings.showLyricsRomaji"  // migrated to `annotation`
        static let annotation = "settings.lyricsAnnotation"
        static let verbatimLyrics = "settings.verbatimLyrics"
        static let volume = "settings.volume"
        static let fmMode = "settings.fmMode"
        /// Removed settings from older builds, deleted at launch.
        static let legacySourceKeys = ["settings.enableUnblock", "settings.enabledUnblockSources"]
        static let autoCheckUpdates = "settings.autoCheckUpdates"
        static let desktopLyrics = "settings.showDesktopLyrics"
        static let automix = "settings.automixEnabled"
        static let equalizerFeature = "settings.equalizerFeatureEnabled"
        /// Removed settings from older builds, deleted at launch.
        static let legacyAutoMixKeys = [
            "settings.automixTransitions", "settings.automixOrder",
            "settings.loudnessCompensation", "settings.audioCacheLimit",
            "settings.gaplessPlayback",
        ]
        #if os(iOS)
        static let motionCover = "settings.motionCover"
        static let motionCoverDataSaver = "settings.motionCoverDataSaver"
        static let keepNowPlayingAwake = "settings.keepNowPlayingAwake"
        static let mixWithOtherApps = "settings.mixWithOtherApps"
        static let showLockScreenLyrics = "settings.showLockScreenLyrics"
        static let shakeToRotate = "settings.shakeToRotate"
        #endif
        static let desktopLyricsCentered = "settings.desktopLyricsCentered"
        static let desktopLyricsLocked = "settings.desktopLyricsLocked"
        #if os(macOS)
        static let customDownloadDirectory = "settings.customDownloadDirectory"
        #endif
        static let wideCoverFlowEnabled = "settings.wideCoverFlowEnabled"
        static let mainWindowAmbientBackground = "settings.showMainWindowAmbientBackground"
        static let mainWindowAmbientBackgroundIntensity = "settings.mainWindowAmbientBackgroundIntensity"
        static let enableAudioCache = "settings.enableAudioCache"
        static let wifiPrefetchCount = "settings.wifiPrefetchCount"
        static let cellularPrefetchCount = "settings.cellularPrefetchCount"
        static let audioCacheSizeMB = "settings.audioCacheSizeMB"
        static let vocalSeparationEnabled = "settings.vocalSeparationEnabled"
        static let vocalSeparationMemoryWarningDismissed = "settings.vocalSeparationMemoryWarningDismissed"
        static let audioCacheAutomatic = "settings.audioCacheAutomatic"
    }

    /// The tier the current network asks for. Set by the network's slider;
    /// a direct change (picking a tier while playing) becomes that slider's value.
    @Published var audioQuality: AudioQuality {
        didSet {
            RunLog.setting("播放音质", oldValue, audioQuality)
            UserDefaults.standard.set(audioQuality.rawValue, forKey: Keys.quality)
            storeActiveLevel()
        }
    }

    @Published var alwaysHighestAudioQuality: Bool {
        didSet {
            RunLog.setting("始终最高音质", oldValue, alwaysHighestAudioQuality)
            UserDefaults.standard.set(alwaysHighestAudioQuality, forKey: Keys.highestQuality)
            storeActiveLevel()
        }
    }

    /// Expected quality on Wi-Fi and wired networks.
    @Published var wifiPlaybackQuality: PlaybackQualityLevel {
        didSet {
            RunLog.setting("Wi-Fi 播放音质", oldValue, wifiPlaybackQuality)
            UserDefaults.standard.set(wifiPlaybackQuality.rawValue, forKey: Keys.wifiQuality)
            if !usesCellularQuality, !isApplyingLevel { applyActiveLevel() }
        }
    }

    /// Expected quality on cellular, a personal hotspot or Low Data Mode.
    @Published var cellularPlaybackQuality: PlaybackQualityLevel {
        didSet {
            RunLog.setting("蜂窝网络播放音质", oldValue, cellularPlaybackQuality)
            UserDefaults.standard.set(cellularPlaybackQuality.rawValue, forKey: Keys.cellularQuality)
            if usesCellularQuality, !isApplyingLevel { applyActiveLevel() }
        }
    }

    /// Whether the current network is metered, so the cellular slider applies.
    @Published private(set) var usesCellularQuality = false

    /// Asks for the spatial mix (Dolby Atmos and the like) first, whatever
    /// the slider says, and plays the slider's tier when a song has none.
    @Published var preferSpatialAudio: Bool {
        didSet { RunLog.setting("优先空间音频", oldValue, preferSpatialAudio); UserDefaults.standard.set(preferSpatialAudio, forKey: Keys.preferSpatialAudio) }
    }

    @Published var playbackSourceMode: PlaybackSourceMode {
        didSet {
            RunLog.setting("音源模式", oldValue, playbackSourceMode)
            UserDefaults.standard.set(playbackSourceMode.rawValue, forKey: Keys.sourceMode)
            AudioCache.invalidateBestOffers()
            Task { await BestOfferMemory.shared.removeAll() }
        }
    }

    /// When enabled, the track's own platform is asked first and plays immediately
    /// if it meets the expected quality; when disabled, every enabled platform and
    /// custom source races strictly in `audioSourceOrder`.
    @Published var preferTrackOwnPlatform: Bool {
        didSet {
            RunLog.setting("优先歌曲原属平台", oldValue, preferTrackOwnPlatform)
            UserDefaults.standard.set(preferTrackOwnPlatform, forKey: Keys.preferTrackOwnPlatform)
            AudioCache.invalidateBestOffers()
            Task { await BestOfferMemory.shared.removeAll() }
        }
    }

    /// Unified priority order of official platforms (`platform:<rawValue>`) and
    /// imported custom sources (`custom:<scriptID>`).
    @Published var audioSourceOrder: [String] {
        didSet {
            UserDefaults.standard.set(audioSourceOrder, forKey: Keys.audioSourceOrder)
            AudioCache.invalidateBestOffers()
            Task { await BestOfferMemory.shared.removeAll() }
        }
    }

    /// Official platform raw values excluded from automatic audio resolution and
    /// the quality-capsule probe. Does not affect library/browse visibility.
    @Published var disabledAudioPlatforms: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(disabledAudioPlatforms).sorted(), forKey: Keys.disabledAudioPlatforms)
            AudioCache.invalidateBestOffers()
            Task { await BestOfferMemory.shared.removeAll() }
        }
    }

    /// Priority order of lyrics sources (`LyricsSource.rawValue`).
    @Published var lyricsSourceOrder: [String] {
        didSet {
            UserDefaults.standard.set(lyricsSourceOrder, forKey: Keys.lyricsSourceOrder)
            Task { await LyricsSelectionCache.shared.clear() }
        }
    }

    /// Lyrics sources (`LyricsSource.rawValue`) excluded from automatic selection.
    /// They remain available for manual selection in the player menu.
    @Published var disabledLyricsSources: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(disabledLyricsSources).sorted(), forKey: Keys.disabledLyricsSources)
            Task { await LyricsSelectionCache.shared.clear() }
        }
    }

    private var isApplyingLevel = false

    var activePlaybackQuality: PlaybackQualityLevel {
        #if os(macOS)
        wifiPlaybackQuality
        #else
        usesCellularQuality ? cellularPlaybackQuality : wifiPlaybackQuality
        #endif
    }

    /// Set once the first network report has arrived; until then the Wi-Fi
    /// slider is assumed.
    private var knowsNetwork = false

    /// Follows the network the device is on: the matching slider becomes the
    /// playback preference. The first report always applies, since the tier
    /// restored from the last session may belong to the other network.
    func updateNetwork(metered: Bool) {
        #if os(macOS)
        guard !knowsNetwork || usesCellularQuality else { return }
        knowsNetwork = true
        usesCellularQuality = false
        applyActiveLevel()
        RunLog.info(.settings, "当前网络：桌面端默认，期望音质 \(activePlaybackQuality.title)")
        #else
        guard !knowsNetwork || metered != usesCellularQuality else { return }
        let previous = activePlaybackQuality
        knowsNetwork = true
        usesCellularQuality = metered
        applyActiveLevel()
        let level = activePlaybackQuality
        RunLog.info(.settings, "当前网络：\(metered ? "蜂窝/计费网络" : "Wi-Fi/常规网络")，期望音质 \(level.title)")
        if level != previous { networkQualityChanged.send(level) }
        #endif
    }

    /// The expected tier changed because the device moved to another kind of
    /// network; the player moves the song that is playing to it.
    let networkQualityChanged = PassthroughSubject<PlaybackQualityLevel, Never>()

    private func applyActiveLevel() {
        let level = activePlaybackQuality
        isApplyingLevel = true
        defer { isApplyingLevel = false }
        if let quality = level.quality {
            if alwaysHighestAudioQuality { alwaysHighestAudioQuality = false }
            if audioQuality != quality { audioQuality = quality }
        } else if !alwaysHighestAudioQuality {
            alwaysHighestAudioQuality = true
        }
    }

    private func storeActiveLevel() {
        guard !isApplyingLevel else { return }
        let level = PlaybackQualityLevel(quality: audioQuality, alwaysHighest: alwaysHighestAudioQuality)
        isApplyingLevel = true
        defer { isApplyingLevel = false }
        #if os(macOS)
        if wifiPlaybackQuality != level {
            wifiPlaybackQuality = level
        }
        #else
        if usesCellularQuality {
            if cellularPlaybackQuality != level { cellularPlaybackQuality = level }
        } else if wifiPlaybackQuality != level {
            wifiPlaybackQuality = level
        }
        #endif
    }

    var preferredPlaybackQuality: AudioQuality {
        activePlaybackQuality.quality ?? .jymaster
    }

    /// Kept per device: what fits one device's storage may not fit another's.
    @Published var downloadQuality: DownloadQuality {
        didSet { RunLog.setting("下载音质", oldValue, downloadQuality); UserDefaults.standard.set(downloadQuality.rawValue, forKey: Keys.downloadQuality) }
    }

    /// The level new downloads request, following the current playback network tier when unset.
    var preferredDownloadQuality: AudioQuality {
        downloadQuality.fixedQuality ?? preferredPlaybackQuality
    }

    /// Automatically scan the iOS Files `Coda` folder for newly added local audio when entering Downloads.
    @Published var autoScanLocalMusic: Bool {
        didSet { RunLog.setting("自动扫描本地音乐", oldValue, autoScanLocalMusic); UserDefaults.standard.set(autoScanLocalMusic, forKey: Keys.autoScanLocalMusic) }
    }

    static let audioCacheSizeRangeMB = 100...10_000
    static let audioCacheSizeStepMB = 100

    /// Use locally stored audio files before resolving a remote source and
    /// retain completed remote playback for future requests.
    @Published var enableAudioCache: Bool {
        didSet { RunLog.setting("歌曲缓存", oldValue, enableAudioCache); UserDefaults.standard.set(enableAudioCache, forKey: Keys.enableAudioCache) }
    }

    static let prefetchCountChoices = [0, 1, 2, 3, 5]

    @Published var wifiPrefetchCount: Int {
        didSet {
            let normalized = Self.prefetchCountChoices.contains(wifiPrefetchCount) ? wifiPrefetchCount : 3
            if normalized != wifiPrefetchCount { wifiPrefetchCount = normalized; return }
            UserDefaults.standard.set(wifiPrefetchCount, forKey: Keys.wifiPrefetchCount)
        }
    }

    @Published var cellularPrefetchCount: Int {
        didSet {
            let normalized = Self.prefetchCountChoices.contains(cellularPrefetchCount) ? cellularPrefetchCount : 0
            if normalized != cellularPrefetchCount { cellularPrefetchCount = normalized; return }
            UserDefaults.standard.set(cellularPrefetchCount, forKey: Keys.cellularPrefetchCount)
        }
    }

    func preferredPrefetchCount(expensiveNetwork: Bool) -> Int {
        #if os(macOS)
        wifiPrefetchCount
        #else
        expensiveNetwork ? cellularPrefetchCount : wifiPrefetchCount
        #endif
    }

    /// Size the song cache from the device's free space instead of
    /// `audioCacheSizeMB`; see `AutomaticCacheLimit`.
    @Published var audioCacheAutomatic: Bool {
        didSet { RunLog.setting("自动缓存上限", oldValue, audioCacheAutomatic); UserDefaults.standard.set(audioCacheAutomatic, forKey: Keys.audioCacheAutomatic) }
    }

    static func normalizedAudioCacheSizeMB(_ value: Int) -> Int {
        let boundedValue = min(
            max(value, audioCacheSizeRangeMB.lowerBound),
            audioCacheSizeRangeMB.upperBound
        )
        let distanceFromLowerBound = boundedValue - audioCacheSizeRangeMB.lowerBound
        return audioCacheSizeRangeMB.lowerBound
            + Int((Double(distanceFromLowerBound) / Double(audioCacheSizeStepMB)).rounded())
                * audioCacheSizeStepMB
    }

    @Published var audioCacheSizeMB: Int {
        didSet {
            let normalizedValue = Self.normalizedAudioCacheSizeMB(audioCacheSizeMB)
            guard normalizedValue == audioCacheSizeMB else {
                audioCacheSizeMB = normalizedValue
                return
            }
            UserDefaults.standard.set(audioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        }
    }

    /// Light, dark, or following the system. Per device: never taken from sync.
    @Published var appearance: AppAppearance {
        didSet { RunLog.setting("主题", oldValue, appearance); UserDefaults.standard.set(appearance.rawValue, forKey: Keys.appearance) }
    }


    @Published var showLyricsTranslation: Bool {
        didSet { RunLog.setting("歌词翻译", oldValue, showLyricsTranslation); UserDefaults.standard.set(showLyricsTranslation, forKey: Keys.showTranslation) }
    }

    /// Check for updates on launch. When off, no update sheet appears
    /// automatically; the user can still check manually (#42).
    @Published var autoCheckUpdates: Bool {
        didSet {
            RunLog.setting("自动检查更新", oldValue, autoCheckUpdates)
            UserDefaults.standard.set(autoCheckUpdates, forKey: Keys.autoCheckUpdates)
            #if os(macOS)
            UpdaterManager.shared.setAutomaticChecks(autoCheckUpdates)
            #endif
        }
    }

    /// Reading shown for Japanese lyrics: a romaji line above, furigana over
    /// the kanji, or nothing.
    @Published var lyricsAnnotation: LyricsAnnotation {
        didSet { RunLog.setting("日语歌词注音", oldValue, lyricsAnnotation); UserDefaults.standard.set(lyricsAnnotation.rawValue, forKey: Keys.annotation) }
    }

    /// Karaoke-style word-by-word highlighting when the song has verbatim
    /// (yrc) lyrics; falls back to line highlighting when it doesn't.
    @Published private(set) var verbatimLyrics = true

    /// Floating desktop lyrics window (LyricsX-style).
    @Published var showDesktopLyrics: Bool {
        didSet { RunLog.setting("桌面歌词", oldValue, showDesktopLyrics); UserDefaults.standard.set(showDesktopLyrics, forKey: Keys.desktopLyrics) }
    }

    /// The AutoMix master switch (MeloX AutoMix, both platforms). Opt-in:
    /// AutoMix analyzes the upcoming track's audio, which costs CPU and,
    /// for streamed tracks, an extra download. When off, playback defaults to
    /// gapless hand-over.
    @Published var automixEnabled: Bool {
        didSet {
            RunLog.setting("AutoMix", oldValue, automixEnabled)
            UserDefaults.standard.set(automixEnabled, forKey: Keys.automix)
        }
    }

    #if os(iOS)
    /// Keep the screen from auto-locking while the now-playing page is shown.
    @Published var keepNowPlayingAwake: Bool {
        didSet { RunLog.setting("播放页常亮", oldValue, keepNowPlayingAwake); UserDefaults.standard.set(keepNowPlayingAwake, forKey: Keys.keepNowPlayingAwake) }
    }

    /// Play alongside other apps' audio. The system does not treat a mixable
    /// app as the Now Playing app, so the lock screen and CarPlay lose the song.
    @Published var mixWithOtherApps: Bool {
        didSet { RunLog.setting("与其他应用同时播放", oldValue, mixWithOtherApps); UserDefaults.standard.set(mixWithOtherApps, forKey: Keys.mixWithOtherApps) }
    }

    @Published var showLockScreenLyrics: Bool {
        didSet { RunLog.setting("锁屏歌词", oldValue, showLockScreenLyrics); UserDefaults.standard.set(showLockScreenLyrics, forKey: Keys.showLockScreenLyrics) }
    }

    /// Match albums with Apple Music's motion artwork and fill the iPhone
    /// player's artwork page with it. Experimental, so off until chosen.
    @Published var motionCoverEnabled: Bool {
        didSet { RunLog.setting("动态封面", oldValue, motionCoverEnabled); UserDefaults.standard.set(motionCoverEnabled, forKey: Keys.motionCover) }
    }

    /// Skip downloading new motion covers on cellular / personal hotspot connections;
    /// already-cached motion covers still play normally.
    @Published var motionCoverDataSaverEnabled: Bool {
        didSet {
            RunLog.setting("动态封面省流模式", oldValue, motionCoverDataSaverEnabled)
            UserDefaults.standard.set(motionCoverDataSaverEnabled, forKey: Keys.motionCoverDataSaver)
        }
    }

    /// Shake the device to flip between portrait and landscape, even with
    /// the system orientation lock on.
    @Published var shakeToRotate: Bool {
        didSet { RunLog.setting("摇一摇切换横竖屏", oldValue, shakeToRotate); UserDefaults.standard.set(shakeToRotate, forKey: Keys.shakeToRotate) }
    }
    #endif

    /// Experimental feature switch controlling whether the equalizer entry is
    /// shown on the player footer; when turned off the EQ is bypassed while
    /// preserving the user's curve and custom presets.
    @Published var equalizerFeatureEnabled: Bool {
        didSet {
            RunLog.setting("音效均衡器", oldValue, equalizerFeatureEnabled)
            UserDefaults.standard.set(equalizerFeatureEnabled, forKey: Keys.equalizerFeature)
            EqualizerStore.shared.refreshOutput()
        }
    }

    /// Lock the desktop-lyrics capsule to the horizontal centre of the screen
    /// instead of the free-drag position (#48).
    @Published var desktopLyricsCentered: Bool {
        didSet { RunLog.setting("桌面歌词水平居中", oldValue, desktopLyricsCentered); UserDefaults.standard.set(desktopLyricsCentered, forKey: Keys.desktopLyricsCentered) }
    }

    /// Lock the desktop-lyrics overlay in place and make it completely click-through.
    @Published var desktopLyricsLocked: Bool {
        didSet { RunLog.setting("锁定桌面歌词", oldValue, desktopLyricsLocked); UserDefaults.standard.set(desktopLyricsLocked, forKey: Keys.desktopLyricsLocked) }
    }

    #if os(macOS)
    /// Optional user-selected download folder on macOS. Nil keeps downloads in the app support store.
    @Published var customDownloadDirectoryPath: String? {
        didSet {
            RunLog.setting("下载目录", oldValue ?? "默认", customDownloadDirectoryPath ?? "默认")
            if let path = customDownloadDirectoryPath, !path.isEmpty {
                UserDefaults.standard.set(path, forKey: Keys.customDownloadDirectory)
            } else {
                UserDefaults.standard.removeObject(forKey: Keys.customDownloadDirectory)
            }
        }
    }
    #endif

    /// Whether Mac and iPad wide windows present supported library/song pages in Cover Flow.
    /// Defaults to true and persists across launches; iPhone landscape always shows Cover Flow.
    @Published var wideCoverFlowEnabled: Bool {
        didSet { RunLog.setting("宽屏封面流", oldValue, wideCoverFlowEnabled); UserDefaults.standard.set(wideCoverFlowEnabled, forKey: Keys.wideCoverFlowEnabled) }
    }

    /// Experimental feature switch controlling whether the Sing / vocal-separation
    /// microphone button is shown in the lyrics view.
    @Published var vocalSeparationEnabled: Bool {
        didSet {
            RunLog.setting("实时人声分离开关", oldValue, vocalSeparationEnabled)
            UserDefaults.standard.set(vocalSeparationEnabled, forKey: Keys.vocalSeparationEnabled)
            SingModeController.shared.handleModelAvailabilityChanged()
        }
    }

    /// Whether the user has dismissed the RAM usage warning when enabling Sing mode.
    /// Automatically reset when the installed vocal-separation model is removed.
    @Published var vocalSeparationMemoryWarningDismissed: Bool {
        didSet {
            UserDefaults.standard.set(vocalSeparationMemoryWarningDismissed, forKey: Keys.vocalSeparationMemoryWarningDismissed)
        }
    }

    static let mainWindowAmbientBackgroundIntensityRange = 0.5...1.5

    /// Retained for compatibility with existing views and older sync records.
    @Published private(set) var showMainWindowAmbientBackground = false

    /// Multiplier applied to the main interface's artwork tint.
    @Published var mainWindowAmbientBackgroundIntensity: Double {
        didSet {
            UserDefaults.standard.set(
                mainWindowAmbientBackgroundIntensity,
                forKey: Keys.mainWindowAmbientBackgroundIntensity
            )
        }
    }
    private init() {
        let defaults = UserDefaults.standard
        let storedQuality = defaults.string(forKey: Keys.quality).flatMap(AudioQuality.init) ?? .exhigh
        let storedHighest = defaults.bool(forKey: Keys.highestQuality)
        audioQuality = storedQuality
        alwaysHighestAudioQuality = storedHighest
        // Both networks start from the single preference older versions kept.
        let legacyLevel = PlaybackQualityLevel(quality: storedQuality, alwaysHighest: storedHighest)
        let wifiLevel = defaults.string(forKey: Keys.wifiQuality).flatMap(PlaybackQualityLevel.init) ?? legacyLevel
        wifiPlaybackQuality = wifiLevel
        cellularPlaybackQuality = defaults.string(forKey: Keys.cellularQuality).flatMap(PlaybackQualityLevel.init) ?? legacyLevel
        // The stored tier is whichever network was last active; start from the
        // Wi-Fi slider until the network monitor reports.
        if let quality = wifiLevel.quality {
            audioQuality = quality
            alwaysHighestAudioQuality = false
        } else {
            alwaysHighestAudioQuality = true
        }
        preferSpatialAudio = defaults.bool(forKey: Keys.preferSpatialAudio)
        playbackSourceMode = defaults.string(forKey: Keys.sourceMode).flatMap(PlaybackSourceMode.init) ?? .auto
        preferTrackOwnPlatform = defaults.object(forKey: Keys.preferTrackOwnPlatform) as? Bool ?? true
        audioSourceOrder = defaults.stringArray(forKey: Keys.audioSourceOrder) ?? []
        disabledAudioPlatforms = Set(defaults.stringArray(forKey: Keys.disabledAudioPlatforms) ?? [])
        lyricsSourceOrder = defaults.stringArray(forKey: Keys.lyricsSourceOrder) ?? []
        disabledLyricsSources = Set(defaults.stringArray(forKey: Keys.disabledLyricsSources) ?? [])
        defaults.removeObject(forKey: Keys.autoPreferSource)
        downloadQuality = defaults.string(forKey: Keys.downloadQuality).flatMap(DownloadQuality.init) ?? .followPlayback
        autoScanLocalMusic = defaults.bool(forKey: Keys.autoScanLocalMusic)
        enableAudioCache = defaults.object(forKey: Keys.enableAudioCache) as? Bool ?? true
        let storedWifiPrefetch = defaults.object(forKey: Keys.wifiPrefetchCount) as? Int ?? 3
        wifiPrefetchCount = Self.prefetchCountChoices.contains(storedWifiPrefetch) ? storedWifiPrefetch : 3
        let storedCellularPrefetch = defaults.object(forKey: Keys.cellularPrefetchCount) as? Int ?? 0
        cellularPrefetchCount = Self.prefetchCountChoices.contains(storedCellularPrefetch) ? storedCellularPrefetch : 0
        // A size somebody chose stays chosen; the untouched default becomes automatic.
        audioCacheAutomatic = defaults.object(forKey: Keys.audioCacheAutomatic) as? Bool
            ?? (defaults.object(forKey: Keys.audioCacheSizeMB) as? Int).map { $0 == AudioCache.defaultMaximumSizeMB } ?? true
        let storedAudioCacheSizeMB = defaults.object(forKey: Keys.audioCacheSizeMB) as? Int
            ?? AudioCache.defaultMaximumSizeMB
        let normalizedAudioCacheSizeMB = Self.normalizedAudioCacheSizeMB(storedAudioCacheSizeMB)
        audioCacheSizeMB = normalizedAudioCacheSizeMB
        defaults.set(normalizedAudioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        appearance = defaults.string(forKey: Keys.appearance).flatMap(AppAppearance.init) ?? .auto
        defaults.removeObject(forKey: "settings.nowPlayingMode")
        showLyricsTranslation = defaults.object(forKey: Keys.showTranslation) as? Bool ?? true
        // Carry over the old on/off romaji toggle for anyone who had it on.
        let storedAnnotation = defaults.string(forKey: Keys.annotation).flatMap(LyricsAnnotation.init)
            ?? (defaults.bool(forKey: Keys.showRomaji) ? .romaji : .off)
        // Furigana no longer has a settings entry; keep only the romaji toggle.
        let annotation = storedAnnotation == .furigana ? LyricsAnnotation.off : storedAnnotation
        lyricsAnnotation = annotation
        defaults.set(annotation.rawValue, forKey: Keys.annotation)
        defaults.set(true, forKey: Keys.verbatimLyrics)
        Keys.legacySourceKeys.forEach(defaults.removeObject(forKey:))
        autoCheckUpdates = defaults.object(forKey: Keys.autoCheckUpdates) as? Bool ?? true
        showDesktopLyrics = defaults.object(forKey: Keys.desktopLyrics) as? Bool ?? false
        let storedAutoMix = defaults.object(forKey: Keys.automix) as? Bool ?? false
        automixEnabled = storedAutoMix
        Keys.legacyAutoMixKeys.forEach(defaults.removeObject(forKey:))
        #if os(iOS)
        keepNowPlayingAwake = defaults.bool(forKey: Keys.keepNowPlayingAwake)
        mixWithOtherApps = defaults.bool(forKey: Keys.mixWithOtherApps)
        showLockScreenLyrics = defaults.object(forKey: Keys.showLockScreenLyrics) as? Bool ?? true
        motionCoverEnabled = defaults.bool(forKey: Keys.motionCover)
        motionCoverDataSaverEnabled = defaults.bool(forKey: Keys.motionCoverDataSaver)
        shakeToRotate = defaults.bool(forKey: Keys.shakeToRotate)
        #endif
        desktopLyricsCentered = defaults.object(forKey: Keys.desktopLyricsCentered) as? Bool ?? false
        desktopLyricsLocked = defaults.object(forKey: Keys.desktopLyricsLocked) as? Bool ?? false
        equalizerFeatureEnabled = defaults.bool(forKey: Keys.equalizerFeature)
        #if os(macOS)
        customDownloadDirectoryPath = defaults.string(forKey: Keys.customDownloadDirectory)
        #endif
        wideCoverFlowEnabled = defaults.object(forKey: Keys.wideCoverFlowEnabled) as? Bool ?? true
        vocalSeparationEnabled = defaults.bool(forKey: Keys.vocalSeparationEnabled)
        vocalSeparationMemoryWarningDismissed = defaults.bool(forKey: Keys.vocalSeparationMemoryWarningDismissed)
        defaults.set(false, forKey: Keys.mainWindowAmbientBackground)
        let storedAmbientBackgroundIntensity = defaults.object(
            forKey: Keys.mainWindowAmbientBackgroundIntensity
        ) as? Double ?? 1
        mainWindowAmbientBackgroundIntensity = min(
            max(storedAmbientBackgroundIntensity, Self.mainWindowAmbientBackgroundIntensityRange.lowerBound),
            Self.mainWindowAmbientBackgroundIntensityRange.upperBound
        )
    }

    // MARK: - Audio & Lyrics Source Preferences

    func isAudioPlatformEnabled(_ provider: MusicProvider) -> Bool {
        !disabledAudioPlatforms.contains(provider.rawValue)
    }

    func setAudioPlatformEnabled(_ provider: MusicProvider, enabled: Bool) {
        if enabled {
            disabledAudioPlatforms.remove(provider.rawValue)
        } else {
            disabledAudioPlatforms.insert(provider.rawValue)
        }
    }

    /// Merges the saved order with currently available platforms and custom sources.
    func resolvedAudioSourceKeys(platforms: [MusicProvider], customSources: [CustomSource]) -> [String] {
        let defaultKeys = platforms.map(AudioSourcePreferenceKey.platform)
            + customSources.map { AudioSourcePreferenceKey.custom($0.id) }
        let valid = Set(defaultKeys)
        var ordered: [String] = []
        var seen = Set<String>()
        for key in audioSourceOrder where valid.contains(key) && seen.insert(key).inserted {
            ordered.append(key)
        }
        for key in defaultKeys where seen.insert(key).inserted {
            ordered.append(key)
        }
        return ordered
    }

    func resetAudioSourcePreferences() {
        preferTrackOwnPlatform = true
        audioSourceOrder = []
        disabledAudioPlatforms = []
    }

    func isLyricsSourceEnabled(_ source: LyricsSource) -> Bool {
        !disabledLyricsSources.contains(source.rawValue)
    }

    func setLyricsSourceEnabled(_ source: LyricsSource, enabled: Bool) {
        if enabled {
            disabledLyricsSources.remove(source.rawValue)
        } else {
            disabledLyricsSources.insert(source.rawValue)
        }
    }

    /// Orders `active` lyrics sources according to `lyricsSourceOrder`, appending
    /// newly discovered sources in their default order.
    func resolvedLyricsSources(active: [LyricsSource]) -> [LyricsSource] {
        let byRaw = Dictionary(uniqueKeysWithValues: active.map { ($0.rawValue, $0) })
        var ordered: [LyricsSource] = []
        var seen = Set<LyricsSource>()
        for raw in lyricsSourceOrder {
            if let source = byRaw[raw], seen.insert(source).inserted {
                ordered.append(source)
            }
        }
        for source in active where seen.insert(source).inserted {
            ordered.append(source)
        }
        return ordered
    }

    func resetLyricsSourcePreferences() {
        lyricsSourceOrder = []
        disabledLyricsSources = []
    }
}

/// Stable keys for unified ordering of official music platforms and imported custom sources.
enum AudioSourcePreferenceKey {
    static func platform(_ provider: MusicProvider) -> String {
        "platform:\(provider.rawValue)"
    }

    static func custom(_ scriptID: String) -> String {
        "custom:\(scriptID)"
    }

    static func provider(from key: String) -> MusicProvider? {
        guard key.hasPrefix("platform:") else { return nil }
        return MusicProvider(rawValue: String(key.dropFirst("platform:".count)))
    }

    static func customID(from key: String) -> String? {
        guard key.hasPrefix("custom:") else { return nil }
        return String(key.dropFirst("custom:".count))
    }

    static func rank(for key: String, order: [String]) -> Int {
        order.firstIndex(of: key) ?? Int.max
    }
}

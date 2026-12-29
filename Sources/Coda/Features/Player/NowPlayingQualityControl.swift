import SwiftUI
import Combine

/// Narrow observable state for the always-mounted scrubber quality badge so
/// unrelated `PlayerService`, `AccountStore`, `SettingsManager`, `DownloadManager`,
/// and `CustomSourceStore` mutations never re-evaluate `NowPlayingQualityControl`
/// while its popover is closed.
@MainActor
private final class QualityBadgeState: ObservableObject {
    struct Snapshot: Equatable {
        var hasTrack: Bool
        var trackID: Int?
        var title: String
        var badgeQuality: AudioQuality?
        var isSwitching: Bool
        var isDownloaded: Bool
        var isCached: Bool
    }

    @Published private(set) var snapshot: Snapshot
    private var cachedQualities: Set<AudioQuality> = []
    private var downloadedQualities: Set<AudioQuality> = []
    private var cachedCheckTask: Task<Void, Never>?
    private var lastCheckedKey: String = ""
    private var cancellables: Set<AnyCancellable> = []

    init() {
        self.snapshot = Self.makeSnapshot(cachedQualities: [], downloadedQualities: [])
        let player = PlayerService.shared
        let downloads = DownloadManager.shared
        let settings = SettingsManager.shared
        Publishers.MergeMany([
            player.$currentTrack.map { $0?.id }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$audioQualityBadgeState.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$servedQuality.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$isSwitchingAudioQuality.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$localAudioPlaybackKind.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            downloads.$offlineTracks.map { _ in () }.eraseToAnyPublisher(),
            downloads.$cachedTrackIDs.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$enableAudioCache.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
        ])
        .sink { [weak self] in
            // Deliver after the originating @Published property finishes mutating.
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        .store(in: &cancellables)
        refreshCachedQualitiesIfNeeded()
    }

    deinit {
        cachedCheckTask?.cancel()
    }

    private func refresh() {
        let next = Self.makeSnapshot(cachedQualities: cachedQualities, downloadedQualities: downloadedQualities)
        if next != snapshot {
            snapshot = next
        }
        refreshCachedQualitiesIfNeeded()
    }

    private func refreshCachedQualitiesIfNeeded() {
        let player = PlayerService.shared
        guard let track = player.currentTrack else {
            lastCheckedKey = ""
            cachedCheckTask?.cancel()
            if !cachedQualities.isEmpty || !downloadedQualities.isEmpty {
                cachedQualities = []
                downloadedQualities = []
                let next = Self.makeSnapshot(cachedQualities: [], downloadedQualities: [])
                if next != snapshot { snapshot = next }
            }
            return
        }
        let trackID = track.id
        let served = player.servedQuality ?? ""
        let localKind = String(describing: player.localAudioPlaybackKind)
        let hasAnyCache = !DownloadManager.shared.cachedTrackIDs.isEmpty
        let isCachedID = DownloadManager.shared.cachedTrackIDs.contains(trackID)
        let matchingOfflineIDs = DownloadManager.shared.matchingOfflineTrackIDs(for: track, downloadedOnly: true)
        let isDownloadedID = DownloadManager.shared.isDownloaded(track: track)
        let cacheEnabled = SettingsManager.shared.enableAudioCache
        let key = "\(trackID):\(served):\(localKind):\(isCachedID):\(hasAnyCache):\(isDownloadedID):\(matchingOfflineIDs):\(cacheEnabled)"
        guard key != lastCheckedKey else { return }
        lastCheckedKey = key
        cachedCheckTask?.cancel()
        let needsCacheCheck = player.localAudioPlaybackKind != .cached && hasAnyCache && cacheEnabled
        let needsDownloadCheck = player.localAudioPlaybackKind != .downloaded && isDownloadedID
        if !needsCacheCheck && !needsDownloadCheck {
            if !cachedQualities.isEmpty || !downloadedQualities.isEmpty {
                cachedQualities = []
                downloadedQualities = []
                let next = Self.makeSnapshot(cachedQualities: [], downloadedQualities: [])
                if next != snapshot { snapshot = next }
            }
            return
        }
        cachedCheckTask = Task { @MainActor [weak self] in
            let cached: Set<AudioQuality> = needsCacheCheck
                ? ((try? await AudioCache.shared.cachedQualities(for: track)) ?? [])
                : []
            var downloaded: Set<AudioQuality> = []
            if needsDownloadCheck {
                for candidateID in matchingOfflineIDs {
                    if let records = try? await OfflineStore.shared.availableRecords(accountScope: DownloadManager.scope, trackID: candidateID) {
                        for record in records where !record.retainedBy.isEmpty {
                            if let q = AudioQuality(rawValue: record.descriptor.identity.quality) {
                                downloaded.insert(q)
                            }
                        }
                    }
                }
            }
            guard !Task.isCancelled, let self, PlayerService.shared.currentTrack?.id == trackID else { return }
            self.cachedQualities = cached
            self.downloadedQualities = downloaded
            let next = Self.makeSnapshot(cachedQualities: cached, downloadedQualities: downloaded)
            if next != self.snapshot { self.snapshot = next }
        }
    }

    private static func makeSnapshot(cachedQualities: Set<AudioQuality>,
                                     downloadedQualities: Set<AudioQuality>) -> Snapshot {
        let player = PlayerService.shared
        let trackID = player.currentTrack?.id
        let currentQuality = player.servedQuality.flatMap(AudioQuality.init(rawValue:))
        let title: String
        let badgeQuality: AudioQuality?
        if player.audioQualityBadgeState == nil, trackID != nil {
            title = String(localized: "音质")
            badgeQuality = nil
        } else {
            switch player.audioQualityBadgeState {
            case .quality(let level):
                let q = AudioQuality(rawValue: level)
                title = q.map { AudioQualityOption(quality: $0, title: "").badgeText } ?? String(localized: "音质")
                badgeQuality = q
            case .externalSource:
                title = currentQuality.map { AudioQualityOption(quality: $0, title: "").badgeText } ?? String(localized: "音质")
                badgeQuality = currentQuality
            case nil:
                title = ""
                badgeQuality = nil
            }
        }
        let displayQuality = currentQuality ?? badgeQuality
        let isDownloaded = player.localAudioPlaybackKind == .downloaded
            || displayQuality.map { downloadedQualities.contains($0) } == true
        let isCached = player.localAudioPlaybackKind == .cached
            || displayQuality.map { cachedQualities.contains($0) } == true
        return Snapshot(
            hasTrack: trackID != nil,
            trackID: trackID,
            title: title,
            badgeQuality: badgeQuality,
            isSwitching: player.isSwitchingAudioQuality,
            isDownloaded: isDownloaded,
            isCached: isCached
        )
    }
}

/// Show the last resolved stream quality until the next stream resolves.
struct NowPlayingQualityControl: View {
    /// The scrubber row's coordinate space, in which `visibleFrame` is reported.
    static let rowSpace = "nowPlayingScrubberRow"
    /// The overlay slot the badge is centred in at the row's bottom edge.
    static let slotSize = CGSize(width: 148, height: 24)
    private static let openPopoverNotification = Notification.Name("NowPlayingQualityControl.openPopover")
    static let popoverPresentationChangedNotification = Notification.Name("NowPlayingQualityControl.popoverPresentationChanged")

    /// The drawn capsule's frame in `rowSpace`, so the scrubber row's finger
    /// fallback can match the visible badge exactly.
    var visibleFrame: Binding<CGRect>? = nil

    /// Opens the quality popover for the current track; shared with the scrubber
    /// row's finger fallback (see `NowPlayingScrubber`).
    @MainActor static func open(player: PlayerService) {
        guard player.currentTrack != nil, !player.isSwitchingAudioQuality,
              !player.autoMixStatus.isActive else { return }
        NotificationCenter.default.post(name: openPopoverNotification, object: nil)
    }

    @StateObject private var badge = QualityBadgeState()
    @ObservedObject private var autoMix = PlayerService.shared.autoMixStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showQualityPopover = false
    #if os(macOS)
    @State private var macPopoverMaxHeight: CGFloat = 360
    #endif

    private static var popoverArrowEdge: Edge {
        #if os(macOS)
        return .top
        #else
        return .bottom
        #endif
    }

    var body: some View {
        let state = badge.snapshot
        ZStack {
            if autoMix.isActive {
                AutoMixStatusPill(status: autoMix)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else if !state.title.isEmpty {
                // Keep the trigger separate from the scrubber gesture.
                qualityMenu(state: state)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: autoMix.isActive)
        .onChange(of: autoMix.isActive) { active in
            if active && showQualityPopover {
                showQualityPopover = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.openPopoverNotification)) { _ in
            let current = badge.snapshot
            guard !autoMix.isActive, !current.title.isEmpty, current.hasTrack,
                  !current.isSwitching else { return }
            showQualityPopover = true
        }
    }

    private func qualityMenu(state: QualityBadgeState.Snapshot) -> some View {
        Button {
            showQualityPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                if state.isSwitching {
                    ProgressView().controlSize(.mini).tint(.white)
                } else if state.isDownloaded {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                } else if state.isCached {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                } else if let badgeQuality = state.badgeQuality,
                          [AudioQuality.lossless, .hires, .jyeffect, .sky, .jymaster].contains(badgeQuality) {
                    QualityWaveMark()
                        .stroke(style: StrokeStyle(lineWidth: 0.85, lineCap: .round, lineJoin: .round))
                        .frame(width: 15, height: 11)
                }
                Text(state.title)
                    .lineLimit(1)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.70))
            .padding(.horizontal, 7)
            .frame(height: 21)
            .overlay {
                Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75)
            }
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Capsule())
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.rowSpace)) } action: { frame in
                visibleFrame?.wrappedValue = frame
            }
            #if os(macOS)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { minY in
                guard minY.isFinite, minY > 0 else { return }
                let available = max(140, min(420, floor(minY - 36)))
                if abs(available - macPopoverMaxHeight) > 1 {
                    macPopoverMaxHeight = available
                }
            }
            #endif
            .frame(maxWidth: .infinity, minHeight: 24)
        }
        .buttonStyle(.plain)
        .disabled(state.title.isEmpty || !state.hasTrack || state.isSwitching)
        .accessibilityLabel("当前音质")
        .accessibilityValue(state.title)
        .accessibilityHint("选择当前歌曲音质")
        .accessibilityIdentifier("nowPlayingAudioQuality")
        .popover(isPresented: $showQualityPopover, attachmentAnchor: .rect(.bounds), arrowEdge: Self.popoverArrowEdge) {
            Group {
                #if os(macOS)
                NowPlayingQualityPopoverContent(
                    isPresented: $showQualityPopover,
                    maxHeight: macPopoverMaxHeight
                )
                #else
                NowPlayingQualityPopoverContent(isPresented: $showQualityPopover)
                #endif
            }
            .preferredColorScheme(.dark)
            .modifier(CompactQualityPopoverPresentation())
        }
        .onChange(of: showQualityPopover) { presented in
            NotificationCenter.default.post(
                name: Self.popoverPresentationChangedNotification,
                object: nil,
                userInfo: ["presented": presented]
            )
        }
        .onDisappear {
            if showQualityPopover {
                showQualityPopover = false
            }
            NotificationCenter.default.post(
                name: Self.popoverPresentationChangedNotification,
                object: nil,
                userInfo: ["presented": false]
            )
        }
    }
}

/// Heavyweight quality & source-switch popover content, mounted only while the
/// popover is actually open so its 6 store subscriptions and network probes stay
/// completely inactive during normal playback.
private struct NowPlayingQualityPopoverContent: View {
    private enum PopoverPage: Equatable { case quality, sources }

    @Binding var isPresented: Bool
    #if os(macOS)
    let maxHeight: CGFloat
    #endif

    @ObservedObject private var player = PlayerService.shared
    @ObservedObject private var account = AccountStore.shared
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var customSources = CustomSourceStore.shared
    @StateObject private var sourceProbe = InlineSourceProbeModel()
    @State private var qualities: [AudioQualityOption] = []
    @State private var externalQualities: [AudioQualityOption] = []
    @State private var loading = false
    @State private var failed = false
    @State private var popoverPage: PopoverPage = .quality
    @State private var cachedQualities: Set<AudioQuality> = []
    @State private var downloadedQualities: Set<AudioQuality> = []
    @State private var cachedQualityOptions: [AudioQualityOption] = []
    @State private var localByteCounts: [AudioQuality: Int64] = [:]

    private var currentQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    private func qualityTitle(_ quality: AudioQuality) -> String {
        AudioQualityOption(quality: quality, title: "").badgeText
    }

    private var isLocalImportedTrack: Bool {
        guard let track = player.currentTrack else { return false }
        return LocalImportedMusic.shared.fileURL(for: track.id) != nil
    }

    private var displayDuration: TimeInterval {
        let trackDuration = player.currentTrack?.duration ?? 0
        if player.isTrial, trackDuration > 0 {
            return trackDuration
        }
        return player.duration > 0 ? player.duration : trackDuration
    }

    /// The track plays from another source (or custom-only mode is active),
    /// so the official platform's tiers do not apply.
    private var playsExternalSource: Bool {
        player.externalSource != nil
            || player.currentExternalSourceID != nil
            || (settings.playbackSourceMode == .custom && !player.playsDownloadedCopy && !isLocalImportedTrack)
    }

    private var activeCustomSourceID: String? {
        if player.playsDownloadedCopy || isLocalImportedTrack { return nil }
        if let pinned = player.pinnedSource, pinned.trackID == player.currentTrack?.id {
            return pinned.pin.sourceID
        }
        if (player.currentExternalSourceID == nil || player.currentExternalSourceID == .custom),
           let name = player.externalSource, !name.isEmpty {
            if let matched = customSources.enabledSources.first(where: { $0.name == name }) {
                return matched.id
            }
            if let matched = customSources.sources.first(where: { $0.name == name }) {
                return matched.id
            }
        }
        if settings.playbackSourceMode == .custom {
            if let track = player.currentTrack,
               let last = CustomSourceResults.shared.lastChosen(AudioSourceQuery(track: track)),
               customSources.enabledSources.contains(where: { $0.id == last.sourceID }) {
                return last.sourceID
            }
            let order = settings.audioSourceOrder
            return customSources.enabledSources.enumerated().min { lhs, rhs in
                let lr = AudioSourcePreferenceKey.rank(for: AudioSourcePreferenceKey.custom(lhs.element.id), order: order)
                let rr = AudioSourcePreferenceKey.rank(for: AudioSourcePreferenceKey.custom(rhs.element.id), order: order)
                return lr != rr ? lr < rr : lhs.offset < rhs.offset
            }?.element.id
        }
        return nil
    }

    private var activeExternalPlatformSourceID: AudioSourceID? {
        if let source = player.currentExternalSourceID, source != .custom {
            return source
        }
        guard activeCustomSourceID == nil, let name = player.externalSource, !name.isEmpty else { return nil }
        return MusicProvider.allCases
            .compactMap(AudioSourceID.init(platform:))
            .first { $0.displayName == name }
    }

    private var isLoadingQualities: Bool {
        if loading { return true }
        if let sourceID = activeCustomSourceID {
            return sourceProbe.isLoading(sourceID: sourceID)
        }
        return false
    }

    /// The serving source's own tiers once loaded; until then the served tier
    /// alone. The served tier always shows the stream actually playing.
    private var externalOptions: [AudioQualityOption] {
        var options = externalQualities
        if let sourceID = activeCustomSourceID {
            let probed = sourceProbe.optionsAndPins(for: sourceID).options
            if !probed.isEmpty {
                options = probed
            }
        }
        if let currentQuality {
            let currentCustomFound: CustomSourceResults.Found? = {
                guard let track = player.currentTrack,
                      let pinned = player.pinnedSource, pinned.trackID == track.id else { return nil }
                return CustomSourceResults.shared.found(AudioSourceQuery(track: track), pinned.pin)
            }()
            let served = AudioQualityOption(
                quality: currentQuality,
                title: player.externalQualityTitle ?? AudioQualityOption.unifiedTitle(quality: currentQuality),
                byteCount: currentCustomFound?.byteCount ?? localByteCounts[currentQuality],
                bitrate: currentCustomFound?.stream.bitrate.map(Double.init) ?? player.externalBitrate.map(Double.init)
            )
            if let index = options.firstIndex(where: { $0.quality == currentQuality }) {
                if options[index].byteCount == nil && (served.byteCount != nil || player.externalQualityTitle != nil) {
                    options[index] = served
                }
            } else {
                options.append(served)
            }
        }
        return AudioQualityOption.unified(options)
    }

    private var options: [AudioQualityOption] {
        var base: [AudioQualityOption]
        if playsExternalSource {
            base = externalOptions
        } else if account.provider(for: player.currentTrack?.id) == .qishui {
            var qishuiOptions = qualities
            if let currentQuality {
                let servedOption = player.servedQishuiQualityOption.flatMap { $0.quality == currentQuality ? $0 : nil }
                if let index = qishuiOptions.firstIndex(where: { $0.quality == currentQuality }) {
                    if let servedOption, qishuiOptions[index].title == currentQuality.displayName {
                        qishuiOptions[index] = servedOption
                    }
                } else {
                    qishuiOptions.append(servedOption ?? .init(quality: currentQuality, title: currentQuality.displayName))
                }
            }
            base = qishuiOptions.sorted { (AudioQuality.allCases.firstIndex(of: $0.quality) ?? 0) < (AudioQuality.allCases.firstIndex(of: $1.quality) ?? 0) }
        } else {
            base = AudioQualityOption.unified(qualities)
        }
        let existing = Set(base.map(\.quality))
        let missingCached = cachedQualityOptions.filter { !existing.contains($0.quality) }
        if !missingCached.isEmpty {
            base = AudioQualityOption.unified(base + missingCached)
        }
        if !localByteCounts.isEmpty {
            base = base.map { option in
                guard option.byteCount == nil, let localBytes = localByteCounts[option.quality], localBytes > 0 else {
                    return option
                }
                var updated = option
                updated.byteCount = localBytes
                return updated
            }
        }
        return base
    }

    var body: some View {
        Group {
            #if os(macOS)
            MacUpwardPopoverScrollContainer(maxHeight: maxHeight) {
                switch popoverPage {
                case .quality:
                    qualityPopoverContent
                case .sources:
                    sourceSwitchPopoverContent
                }
            }
            #else
            switch popoverPage {
            case .quality:
                qualityPopoverContent
            case .sources:
                sourceSwitchPopoverContent
            }
            #endif
        }
        .task(id: "\(player.currentTrack?.id ?? 0):\(account.offlineScope ?? ""):\(settings.playbackSourceMode.rawValue):\(player.currentExternalSourceID?.rawValue ?? ""):\(player.pinnedSource?.pin.sourceID ?? ""):\(activeCustomSourceID ?? "")") {
            await loadQualities()
        }
        .task(id: "\(player.currentTrack?.id ?? 0):\(player.servedQuality ?? ""):\(String(describing: player.localAudioPlaybackKind)):\(player.currentExternalSourceID?.rawValue ?? ""):\(player.currentTrack.map { downloads.isDownloaded(track: $0) } ?? false):\(downloads.offlineTracks.count)") {
            await loadCachedQualities()
        }
        .onChange(of: player.currentTrack?.id) { _ in
            popoverPage = .quality
            sourceProbe.reset()
        }
        .onChange(of: settings.playbackSourceMode) { _ in
            sourceProbe.reset()
        }
        .onChange(of: settings.disabledAudioPlatforms) { _ in
            sourceProbe.reset()
        }
        .onChange(of: settings.audioSourceOrder) { _ in
            sourceProbe.reset()
        }
        .onChange(of: settings.preferTrackOwnPlatform) { _ in
            sourceProbe.reset()
        }
        .onDisappear {
            sourceProbe.reset()
        }
    }

    private func isOptionSelected(_ option: AudioQualityOption) -> Bool {
        if let currentQuality {
            return currentQuality == option.quality
        }
        return settings.preferredPlaybackQuality == option.quality
    }

    private var currentSourceHeader: (icon: String?, text: String)? {
        guard let track = player.currentTrack else { return nil }
        if player.playsDownloadedCopy {
            return ("arrow.down.circle.fill", String(localized: "已下载文件"))
        }
        if player.currentExternalSourceID == .custom,
           let pinned = player.pinnedSource, pinned.trackID == track.id {
            return (nil, String(localized: "\(pinned.pin.sourceName) · 音源"))
        }
        if let source = activeExternalPlatformSourceID {
            return ("checkmark.seal.fill", source.displayName)
        }
        if (player.currentExternalSourceID == nil || player.currentExternalSourceID == .custom),
           let name = player.externalSource, !name.isEmpty {
            return (nil, String(localized: "\(name) · 音源"))
        }
        if let sourceID = activeCustomSourceID,
           let customSource = customSources.sources.first(where: { $0.id == sourceID }) {
            return (nil, String(localized: "\(customSource.name) · 音源"))
        }
        if settings.playbackSourceMode == .custom && !isLocalImportedTrack {
            return (nil, String(localized: "自定义音源"))
        }
        if let source = player.currentExternalSourceID {
            return (nil, String(localized: "\(source.displayName) · 音源"))
        }
        return ("checkmark.seal.fill", track.provider.name)
    }

    private var qualityPopoverContent: some View {
        VStack(alignment: .center, spacing: 2) {
            if let header = currentSourceHeader {
                HStack(spacing: 5) {
                    if let icon = header.icon {
                        Image(systemName: icon)
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    Text(header.text)
                        .font(.system(size: 12.5, weight: .regular))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.55))
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 18)
                .padding(.top, 2)
                .padding(.bottom, 6)
                Divider()
                    .overlay(Color.white.opacity(0.14))
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
            }
            ForEach(options) { option in
                let selected = isOptionSelected(option)
                let isDownloaded = downloadedQualities.contains(option.quality)
                let isLocallyAvailable = cachedQualities.contains(option.quality) || isDownloaded
                let isOfficialUnpermitted: Bool = {
                    guard let trackID = player.currentTrack?.id,
                          activeCustomSourceID == nil,
                          player.currentExternalSourceID != .custom,
                          settings.playbackSourceMode != .custom else { return false }
                    return player.isOfficialQualityUnpermitted(
                        option.quality,
                        for: trackID,
                        sourceID: activeExternalPlatformSourceID
                    )
                }()
                let isUnpermitted = !isLocallyAvailable && (option.restriction != nil || isOfficialUnpermitted)
                Button {
                    let customPin = activeCustomSourceID.flatMap { sourceProbe.optionsAndPins(for: $0).pins[option.quality] }
                    isPresented = false
                    if isLocallyAvailable {
                        Task { await player.switchAudioQuality(to: option.quality, alwaysHighest: false, persistPreference: false) }
                    } else if let customPin {
                        Task { await player.switchSource(to: .custom(customPin)) }
                    } else {
                        Task { await player.switchAudioQuality(to: option.quality, alwaysHighest: false, persistPreference: false) }
                    }
                } label: {
                    HStack(spacing: 0) {
                        Text(option.badgeText)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(isLocallyAvailable ? Color.black.opacity(0.85) : Color.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(minWidth: 64)
                            .background {
                                if isLocallyAvailable {
                                    Capsule()
                                        .fill(Color.white)
                                }
                            }
                            .overlay {
                                if !isLocallyAvailable {
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.45), lineWidth: 1)
                                }
                            }
                        Spacer(minLength: 10)
                        if let sizeText = option.fileSizeText(duration: displayDuration) {
                            Text(sizeText)
                                .font(.system(size: 15, weight: selected ? .medium : .regular))
                                .monospacedDigit()
                                .multilineTextAlignment(.center)
                                .foregroundStyle(selected ? Color.white : Color.white.opacity(0.62))
                        }
                        Spacer(minLength: 10)
                        Group {
                            if isUnpermitted {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Color.white.opacity(0.45))
                            } else if isDownloaded {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .opacity(selected ? 1 : 0.55)
                            } else {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .opacity(selected ? 1 : 0)
                            }
                        }
                        .frame(width: 18)
                    }
                    .padding(.leading, 18)
                    .padding(.trailing, 16)
                    .padding(.vertical, 9)
                    .opacity(isUnpermitted ? 0.38 : 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isUnpermitted)
            }
            if isLoadingQualities {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("正在获取音质…")
                        .font(.system(size: 14.5))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
            if failed && !playsExternalSource {
                Button {
                    Task { await loadQualities() }
                } label: {
                    Text("重新获取音质列表")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if !isLoadingQualities && options.isEmpty {
                Text("当前音源暂无可切换音质")
                    .font(.system(size: 14.5))
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            if let track = player.currentTrack, canSwitchSource(for: track) {
                Divider()
                    .overlay(Color.white.opacity(0.16))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 4)
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        popoverPage = .sources
                    }
                    sourceProbe.probeIfNeeded(
                        track: track,
                        mode: settings.playbackSourceMode,
                        currentOfficialQuality: isPlayingOfficial ? currentQuality : nil,
                        currentExternalPlatform: activeExternalPlatformSourceID.map { ($0, currentQuality) }
                    )
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 13, weight: .medium))
                        Text("切换音源")
                            .font(.system(size: 14.5, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("playbackSourcePicker")
            }
        }
        .padding(.vertical, 10)
        .frame(width: 236)
    }

    // MARK: - Inline source switcher (secondary popover page)

    private var sourceSwitchPopoverContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        popoverPage = .quality
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("返回")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.82))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Text("切换音源")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))

                Spacer(minLength: 4)

                Button {
                    if let track = player.currentTrack {
                        sourceProbe.probeIfNeeded(
                            track: track,
                            mode: settings.playbackSourceMode,
                            currentOfficialQuality: isPlayingOfficial ? currentQuality : nil,
                            currentExternalPlatform: activeExternalPlatformSourceID.map { ($0, currentQuality) },
                            force: true
                        )
                    }
                } label: {
                    Group {
                        if sourceProbe.isAnyLoading {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.76))
                        }
                    }
                    .frame(width: 28, height: 24, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(sourceProbe.isAnyLoading)
                .accessibilityLabel("重新查询音源")
            }
            .padding(.horizontal, 18)
            .padding(.top, 2)
            .padding(.bottom, 6)

            Divider()
                .overlay(Color.white.opacity(0.14))
                .padding(.horizontal, 18)
                .padding(.bottom, 4)

            if let track = player.currentTrack {
                let entries = sourceProbe.sortedEntries(for: settings.playbackSourceMode)
                #if os(macOS)
                sourceEntriesList(entries, track: track)
                #else
                if entries.count > 6 {
                    ScrollView {
                        sourceEntriesList(entries, track: track)
                    }
                    .frame(maxHeight: 300)
                } else {
                    sourceEntriesList(entries, track: track)
                }
                #endif
            }
        }
        .padding(.vertical, 10)
        .frame(width: 236)
    }

    private func sourceEntriesList(_ entries: [InlineSourceProbeModel.Entry], track: Track) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if entries.isEmpty {
                Text("暂无已启用的音源")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
            } else {
                ForEach(entries) { entry in
                    switch entry {
                    case .official:
                        officialSourceRow(track: track)
                    case .platform(let probe):
                        platformSourceRow(probe)
                    case .custom(let source):
                        customSourceRow(source)
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: entries.map(\.id))
    }

    private var isPlayingOfficial: Bool {
        settings.playbackSourceMode != .custom
            && player.currentExternalSourceID == nil
            && (player.externalSource?.isEmpty ?? true)
            && !player.playsDownloadedCopy
            && !isLocalImportedTrack
    }

    private func canSwitchSource(for track: Track) -> Bool {
        let disabled = settings.disabledAudioPlatforms
        let hasOtherOfficial = AggregateMode.shared.browsingProviders.contains(where: {
            $0 != track.provider && !disabled.contains($0.rawValue)
        }) || PluginManager.shared.foreignAudioSources.contains(where: { source in
            source.id.platform.map { !disabled.contains($0.rawValue) } ?? true
        })
        let ownEnabled = !disabled.contains(track.provider.rawValue)
        switch settings.playbackSourceMode {
        case .auto:
            return customSources.hasEnabledSources || hasOtherOfficial || (!isPlayingOfficial && ownEnabled)
        case .official:
            return hasOtherOfficial || (!isPlayingOfficial && ownEnabled)
        case .custom:
            return customSources.enabledSources.count > 1
                || (customSources.hasEnabledSources && player.currentExternalSourceID != .custom)
        }
    }

    private func isPlayingCustomSource(_ source: DownloadSourceSearch.Source) -> Bool {
        if let pinned = player.pinnedSource, pinned.trackID == player.currentTrack?.id {
            return pinned.pin.sourceID == source.id
        }
        if (player.currentExternalSourceID == nil || player.currentExternalSourceID == .custom),
           let name = player.externalSource, !name.isEmpty {
            return name == source.name
        }
        return false
    }

    private func officialSourceRow(track: Track) -> some View {
        let isCurrent = isPlayingOfficial
        let availability = sourceProbe.officialState
        let isAvailable: Bool
        let isChecking: Bool
        let trailingText: String?
        let targetQuality: AudioQuality?
        switch availability {
        case .idle, .checking:
            isAvailable = false
            isChecking = true
            trailingText = nil
            targetQuality = nil
        case .available(let quality):
            isAvailable = true
            isChecking = false
            trailingText = AudioQualityOption.unifiedTitle(quality: quality)
            targetQuality = quality
        case .unavailable(let reason):
            isAvailable = false
            isChecking = false
            trailingText = reason
            targetQuality = nil
        }

        return Button {
            guard let targetQuality else { return }
            isPresented = false
            if !isCurrent {
                let cachedData = sourceProbe.officialSongData
                Task { await player.switchSource(to: .official(targetQuality), prefetchedOfficial: cachedData) }
            }
        } label: {
            sourcePopoverRowLabel(
                icon: "checkmark.seal.fill",
                title: track.provider.name,
                trailingText: trailingText,
                isLoading: isChecking,
                isAvailable: isAvailable,
                isCurrent: isCurrent
            )
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable || player.isSwitchingAudioQuality)
    }

    private func platformSourceRow(_ probe: InlineSourceProbeModel.PlatformProbe) -> some View {
        let isCurrent = activeExternalPlatformSourceID == probe.sourceID && !player.playsDownloadedCopy
        let isAvailable: Bool
        let isChecking: Bool
        let trailingText: String?
        let targetQuality: AudioQuality?
        switch probe.state {
        case .idle, .checking:
            isAvailable = false
            isChecking = true
            trailingText = nil
            targetQuality = nil
        case .available(let quality):
            isAvailable = true
            isChecking = false
            trailingText = AudioQualityOption.unifiedTitle(quality: quality)
            targetQuality = quality
        case .unavailable(let reason):
            isAvailable = false
            isChecking = false
            trailingText = reason
            targetQuality = nil
        }

        return Button {
            guard let targetQuality else { return }
            isPresented = false
            if !isCurrent {
                let cachedStream = probe.stream
                Task { await player.switchSource(to: .platform(probe.sourceID, targetQuality), prefetchedStream: cachedStream) }
            }
        } label: {
            sourcePopoverRowLabel(
                icon: "checkmark.seal.fill",
                title: probe.name,
                trailingText: trailingText,
                isLoading: isChecking,
                isAvailable: isAvailable,
                isCurrent: isCurrent
            )
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable || player.isSwitchingAudioQuality)
    }

    private func customSourceRow(_ source: DownloadSourceSearch.Source) -> some View {
        let isCurrent = isPlayingCustomSource(source)
        let isAvailable = source.foundCount > 0
        let trailingText: String?
        if source.foundCount > 0 {
            trailingText = String(localized: "\(source.foundCount) 个可用")
        } else if source.isLoading || !source.hasStarted {
            trailingText = nil
        } else {
            trailingText = String(localized: "暂无可用")
        }

        return Button {
            guard let pin = sourceProbe.preferredPin(for: source, preferredQuality: settings.preferredPlaybackQuality) else {
                return
            }
            isPresented = false
            if !isCurrent {
                Task { await player.switchSource(to: .custom(pin)) }
            }
        } label: {
            sourcePopoverRowLabel(
                icon: nil,
                title: source.name,
                trailingText: trailingText,
                isLoading: source.isLoading,
                isAvailable: isAvailable,
                isCurrent: isCurrent
            )
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable || player.isSwitchingAudioQuality)
    }

    private func sourcePopoverRowLabel(
        icon: String?,
        title: String,
        trailingText: String?,
        isLoading: Bool,
        isAvailable: Bool,
        isCurrent: Bool
    ) -> some View {
        let dimmed = !isAvailable && !isLoading
        return HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(dimmed ? Color.white.opacity(0.38) : Color.white.opacity(0.88))
                }
                Text(title)
                    .font(.system(size: 15.5, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(dimmed ? Color.white.opacity(0.42) : Color.white.opacity(0.95))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if let trailingText, !trailingText.isEmpty {
                    Text(trailingText)
                        .font(.system(size: 13.5, weight: isCurrent ? .medium : .regular))
                        .foregroundStyle(dimmed ? Color.white.opacity(0.38) : Color.white.opacity(0.65))
                        .lineLimit(1)
                }
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                } else if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.white)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    @MainActor
    private func loadQualities(clearExisting: Bool = true) async {
        guard let track = player.currentTrack else { qualities = []; externalQualities = []; return }
        let id = track.id
        if let sourceID = activeCustomSourceID {
            qualities = []
            externalQualities = []
            loading = false
            failed = false
            sourceProbe.attachSearchIfNeeded(track: track)
            if isPresented {
                sourceProbe.probeSourceIfNeeded(track: track, sourceID: sourceID, force: true)
            }
            return
        }
        if let source = activeExternalPlatformSourceID {
            if clearExisting { externalQualities = [] }
            loading = true
            failed = false
            let result = (try? await AudioSourceResolver.qualityOptions(for: track, source: source)) ?? []
            guard !Task.isCancelled, player.currentTrack?.id == id,
                  activeExternalPlatformSourceID == source else { return }
            externalQualities = result
            loading = false
            return
        }
        if player.currentExternalSourceID == .custom
            || settings.playbackSourceMode == .custom
            || isLocalImportedTrack
            || (player.servedQuality == nil && !settings.isAudioPlatformEnabled(track.provider)) {
            qualities = []
            externalQualities = []
            loading = false
            failed = false
            return
        }
        let scope = account.offlineScope
        if clearExisting {
            qualities = []
            if playsExternalSource { externalQualities = [] }
        }
        loading = true
        failed = false
        if let platformSong = track.platformSong {
            _ = try? PlatformCatalogStore.shared.register(platformSong)
        }
        do {
            let result = try await MusicLibrary.songAudioQualityOptions(id: id)
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            if playsExternalSource {
                externalQualities = result
            } else {
                qualities = result
            }
            loading = false
        } catch {
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            loading = false
            failed = true
        }
    }

    @MainActor
    private func loadCachedQualities() async {
        guard let track = player.currentTrack else {
            cachedQualities = []
            downloadedQualities = []
            cachedQualityOptions = []
            localByteCounts = [:]
            return
        }
        let id = track.id
        var cachedSet: Set<AudioQuality> = []
        var downloadedSet: Set<AudioQuality> = []
        var byteCounts: [AudioQuality: Int64] = [:]
        if SettingsManager.shared.enableAudioCache,
           let entries = try? await AudioCache.shared.cachedEntries(for: track) {
            for entry in entries {
                if let q = AudioQuality(rawValue: entry.metadata.servedQuality ?? entry.metadata.requestedQuality) {
                    cachedSet.insert(q)
                    let diskBytes = (try? entry.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                    let size = diskBytes ?? entry.metadata.byteCount
                    if size > 0 {
                        byteCounts[q] = max(byteCounts[q] ?? 0, size)
                    }
                }
            }
        }
        for candidateID in DownloadManager.shared.matchingOfflineTrackIDs(for: track, downloadedOnly: true) {
            if let records = try? await OfflineStore.shared.availableRecords(accountScope: DownloadManager.scope, trackID: candidateID) {
                for record in records where !record.retainedBy.isEmpty {
                    if let q = AudioQuality(rawValue: record.descriptor.identity.quality) {
                        downloadedSet.insert(q)
                        let size = record.storedByteCount ?? record.descriptor.byteCount
                        if size > 0 {
                            byteCounts[q] = max(byteCounts[q] ?? 0, size)
                        }
                    }
                }
            }
        }
        guard !Task.isCancelled, player.currentTrack?.id == id else { return }
        cachedQualities = cachedSet
        downloadedQualities = downloadedSet
        localByteCounts = byteCounts
        cachedQualityOptions = cachedSet.union(downloadedSet)
            .sorted { (AudioQuality.allCases.firstIndex(of: $0) ?? 0) < (AudioQuality.allCases.firstIndex(of: $1) ?? 0) }
            .map { AudioQualityOption(quality: $0, title: qualityTitle($0), byteCount: byteCounts[$0]) }
    }
}
/// Three flowing strokes identify lossless/high-resolution audio without a
private struct CompactQualityPopoverPresentation: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            content.presentationCompactAdaptation(.popover)
        } else {
            content
        }
    }
}

#if os(macOS)
/// Keeps macOS popovers strictly within the space above the anchor pill so
/// AppKit never auto-flips downward, shrinking to natural height when content
/// fits and scrolling smoothly only when it overflows.
private struct MacUpwardPopoverScrollContainer<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var measuredHeight: CGFloat = 0

    var body: some View {
        let measuredContent = content()
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard height.isFinite, height > 0 else { return }
                if abs(height - measuredHeight) > 0.5 {
                    measuredHeight = height
                }
            }

        if measuredHeight > maxHeight + 1 {
            ScrollView(.vertical) {
                measuredContent
            }
            .frame(height: maxHeight)
        } else {
            measuredContent
                .frame(maxHeight: maxHeight, alignment: .top)
                .clipped()
        }
    }
}
#endif

/// disclosure arrow. The mark remains crisp at the compact badge size.
private struct QualityWaveMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width * 0.72
        for wave in 0..<3 {
            let offset = CGFloat(wave) * rect.width * 0.14
            for step in 0...32 {
                let t = CGFloat(step) / 32
                let point = CGPoint(
                    x: rect.minX + offset + width * t,
                    y: rect.midY - sin(t * .pi * 2) * rect.height * 0.38
                )
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        return path
    }
}

/// Probes official and enabled custom sources inline inside the audio quality
/// popover, caching results per track until track change or manual refresh.
@MainActor
private final class InlineSourceProbeModel: ObservableObject {
    enum OfficialAvailability: Equatable, Sendable {
        case idle
        case checking
        case available(AudioQuality)
        case unavailable(String)
    }

    struct PlatformProbe: Identifiable {
        let sourceID: AudioSourceID
        let name: String
        var state: OfficialAvailability
        var stream: AudioSourceStream?
        var id: String { sourceID.rawValue }
    }

    enum Entry: Identifiable {
        case official
        case platform(PlatformProbe)
        case custom(DownloadSourceSearch.Source)

        var id: String {
            switch self {
            case .official: return "official"
            case .platform(let probe): return "platform:\(probe.id)"
            case .custom(let source): return "custom:\(source.id)"
            }
        }
    }

    @Published private(set) var officialState: OfficialAvailability = .idle
    @Published private(set) var officialSongData: SongURLData?
    @Published private(set) var platformProbes: [PlatformProbe] = []
    @Published private(set) var sources: [DownloadSourceSearch.Source] = []

    private var trackID: Int?
    private var probedTrackProvider: MusicProvider = .netease
    private var showOfficial = true
    private var probedMode: PlaybackSourceMode?
    private var hasStarted = false
    private var officialTask: Task<Void, Never>?
    private var platformTask: Task<Void, Never>?
    private var search: DownloadSourceSearch?
    private var searchCancellable: AnyCancellable?

    var isAnyLoading: Bool {
        if case .checking = officialState { return true }
        if platformProbes.contains(where: { if case .checking = $0.state { return true }; return false }) {
            return true
        }
        return search?.isSearching == true || sources.contains(where: \.isLoading)
    }

    /// Available sources first, in-flight sources in the middle, unavailable
    /// sources sunk to the bottom. Within each group, entries follow the user's
    /// unified `audioSourceOrder` (keeping `.official` first when
    /// `preferTrackOwnPlatform` is enabled).
    func sortedEntries(for mode: PlaybackSourceMode) -> [Entry] {
        var bucket0: [Entry] = []
        var bucket1: [Entry] = []
        var bucket2: [Entry] = []

        if mode.usesOfficial {
            if showOfficial {
                switch officialState {
                case .available:
                    bucket0.append(.official)
                case .idle, .checking:
                    bucket1.append(.official)
                case .unavailable:
                    bucket2.append(.official)
                }
            }

            for probe in platformProbes {
                switch probe.state {
                case .available:
                    bucket0.append(.platform(probe))
                case .idle, .checking:
                    bucket1.append(.platform(probe))
                case .unavailable:
                    bucket2.append(.platform(probe))
                }
            }
        }

        if mode.usesCustom {
            for source in sources {
                if source.foundCount > 0 {
                    bucket0.append(.custom(source))
                } else if source.isLoading || !source.hasStarted {
                    bucket1.append(.custom(source))
                } else {
                    bucket2.append(.custom(source))
                }
            }
        }

        let settings = SettingsManager.shared
        let order = settings.audioSourceOrder
        let preferOwn = settings.preferTrackOwnPlatform
        let ownProvider = probedTrackProvider
        func entryRank(_ entry: Entry) -> Int {
            switch entry {
            case .official:
                return preferOwn ? -1 : AudioSourcePreferenceKey.rank(for: AudioSourcePreferenceKey.platform(ownProvider), order: order)
            case .platform(let probe):
                let key = probe.sourceID.platform.map(AudioSourcePreferenceKey.platform) ?? probe.sourceID.rawValue
                return AudioSourcePreferenceKey.rank(for: key, order: order)
            case .custom(let source):
                return AudioSourcePreferenceKey.rank(for: AudioSourcePreferenceKey.custom(source.id), order: order)
            }
        }
        func sortBucket(_ items: [Entry]) -> [Entry] {
            items.enumerated().sorted { lhs, rhs in
                let lr = entryRank(lhs.element)
                let rr = entryRank(rhs.element)
                return lr != rr ? lr < rr : lhs.offset < rhs.offset
            }.map(\.element)
        }

        return sortBucket(bucket0) + sortBucket(bucket1) + sortBucket(bucket2)
    }

    /// Ensures a `DownloadSourceSearch` exists for `track` so already-known
    /// `CustomSourceResults` are reflected without triggering a full probe.
    func attachSearchIfNeeded(track: Track) {
        if trackID == track.id, search != nil {
            search?.refresh()
            return
        }
        reset()
        trackID = track.id
        let newSearch = DownloadSourceSearch(track: track, firstFoundOnly: false)
        search = newSearch
        sources = newSearch.sources
        searchCancellable = newSearch.$sources.sink { [weak self] updated in
            self?.sources = updated
        }
    }

    /// Probes a single custom source to discover all of its available qualities.
    func probeSourceIfNeeded(track: Track, sourceID: String, force: Bool = false) {
        attachSearchIfNeeded(track: track)
        search?.startSource(id: sourceID, force: force)
    }

    func isLoading(sourceID: String) -> Bool {
        sources.first(where: { $0.id == sourceID })?.isLoading == true
    }

    /// Returns all currently discovered quality options and pins for `sourceID`.
    func optionsAndPins(for sourceID: String) -> (options: [AudioQualityOption], pins: [AudioQuality: CustomSourcePin]) {
        guard let source = sources.first(where: { $0.id == sourceID }) else { return ([], [:]) }
        var bestByQuality: [AudioQuality: (pin: CustomSourcePin, found: DownloadCandidateResult.Found)] = [:]
        for entry in source.sortedEntries {
            guard case .found(let found)? = entry.row.result else { continue }
            if let existing = bestByQuality[found.quality] {
                let newMatchesToken = CustomSourcePin.quality(token: entry.row.pin.token) == found.quality
                let oldMatchesToken = CustomSourcePin.quality(token: existing.pin.token) == found.quality
                if newMatchesToken != oldMatchesToken {
                    if newMatchesToken {
                        bestByQuality[found.quality] = (entry.row.pin, found)
                    }
                } else if (found.byteCount ?? 0) > (existing.found.byteCount ?? 0) {
                    bestByQuality[found.quality] = (entry.row.pin, found)
                }
            } else {
                bestByQuality[found.quality] = (entry.row.pin, found)
            }
        }
        let options = bestByQuality.values.map { item in
            AudioQualityOption(
                quality: item.found.quality,
                title: AudioQualityOption.unifiedTitle(quality: item.found.quality),
                byteCount: item.found.byteCount,
                bitrate: item.found.bitrate
            )
        }
        let pins = bestByQuality.mapValues(\.pin)
        return (options, pins)
    }

    func probeIfNeeded(
        track: Track,
        mode: PlaybackSourceMode,
        currentOfficialQuality: AudioQuality? = nil,
        currentExternalPlatform: (AudioSourceID, AudioQuality?)? = nil,
        force: Bool = false
    ) {
        if !force, trackID == track.id, probedMode == mode, hasStarted {
            if mode.usesOfficial {
                if let currentOfficialQuality, case .unavailable = officialState {
                    officialState = .available(currentOfficialQuality)
                }
                if let (sourceID, quality) = currentExternalPlatform, let quality,
                   let index = platformProbes.firstIndex(where: { $0.sourceID == sourceID }),
                   case .unavailable = platformProbes[index].state {
                    platformProbes[index].state = .available(quality)
                }
            }
            return
        }
        if force || trackID != track.id || probedMode != mode {
            reset()
        }
        trackID = track.id
        probedTrackProvider = track.provider
        probedMode = mode
        hasStarted = true

        if mode.usesOfficial {
            let ownEnabled = SettingsManager.shared.isAudioPlatformEnabled(track.provider)
            showOfficial = ownEnabled
            if showOfficial {
                if !force, let currentOfficialQuality {
                    officialState = .available(currentOfficialQuality)
                } else {
                    officialState = .checking
                    officialTask = Task { [weak self] in
                        let (state, data) = await Self.checkOfficial(track: track)
                        guard !Task.isCancelled, let self, self.trackID == track.id else { return }
                        self.officialState = state
                        self.officialSongData = data
                    }
                }
            } else {
                officialState = .idle
            }

            let wantedQuality = SettingsManager.shared.preferredPlaybackQuality
            let query = AudioSourceQuery(track: track)
            platformTask = Task { [weak self] in
                let candidates = await AudioSourceResolver.platformCandidates(query, excluding: [], purpose: .playback)
                guard !Task.isCancelled, let self, self.trackID == track.id else { return }
                let initial: [PlatformProbe] = candidates.map { source in
                    if !force, let current = currentExternalPlatform, current.0 == source.id, let quality = current.1 {
                        return PlatformProbe(sourceID: source.id, name: source.id.displayName, state: .available(quality))
                    }
                    return PlatformProbe(sourceID: source.id, name: source.id.displayName, state: .checking)
                }
                self.platformProbes = initial
                guard DownloadManager.shared.network.connected else {
                    for index in self.platformProbes.indices {
                        if case .checking = self.platformProbes[index].state {
                            self.platformProbes[index].state = .unavailable(String(localized: "无网络"))
                        }
                    }
                    return
                }
                await withTaskGroup(of: (AudioSourceID, OfficialAvailability, AudioSourceStream?).self) { group in
                    for source in candidates {
                        if !force, let current = currentExternalPlatform, current.0 == source.id, current.1 != nil {
                            continue
                        }
                        group.addTask {
                            let outcome = await AudioSourceResolver.attempt(
                                source, query: query, quality: wantedQuality,
                                timeout: AudioSourceResolver.timeout(for: source.id)
                            )
                            switch outcome {
                            case .found(let stream):
                                return (source.id, .available(stream.quality ?? wantedQuality), stream)
                            case .failed(let reason):
                                return (source.id, .unavailable(Self.shortUnavailableLabel(from: reason)), nil)
                            }
                        }
                    }
                    for await (sourceID, state, stream) in group {
                        guard !Task.isCancelled, self.trackID == track.id else { return }
                        if let index = self.platformProbes.firstIndex(where: { $0.sourceID == sourceID }) {
                            self.platformProbes[index].state = state
                            self.platformProbes[index].stream = stream
                        }
                    }
                }
            }
        }

        if mode.usesCustom, CustomSourceStore.shared.hasEnabledSources {
            if search == nil {
                let newSearch = DownloadSourceSearch(track: track, firstFoundOnly: false)
                search = newSearch
                sources = newSearch.sources
                searchCancellable = newSearch.$sources.sink { [weak self] updated in
                    self?.sources = updated
                }
            }
            search?.start()
        }
    }

    func reset() {
        officialTask?.cancel()
        officialTask = nil
        platformTask?.cancel()
        platformTask = nil
        search?.cancel()
        search = nil
        searchCancellable = nil
        officialState = .idle
        officialSongData = nil
        showOfficial = true
        platformProbes = []
        sources = []
        trackID = nil
        probedMode = nil
        hasStarted = false
    }

    /// Picks the best pin for a custom source: exact preferred quality if
    /// available, else highest tier not exceeding preference, else highest tier.
    func preferredPin(for source: DownloadSourceSearch.Source, preferredQuality: AudioQuality) -> CustomSourcePin? {
        let foundEntries: [(pin: CustomSourcePin, value: DownloadCandidateResult.Found)] = source.sortedEntries.compactMap { entry in
            if case .found(let value)? = entry.row.result {
                return (entry.row.pin, value)
            }
            return nil
        }
        guard !foundEntries.isEmpty else { return nil }
        if let exactTier = foundEntries.first(where: { $0.value.quality == preferredQuality }) {
            return exactTier.pin
        }
        let targetRank = DownloadSourceSearch.rank(preferredQuality)
        if let exact = foundEntries.first(where: { DownloadSourceSearch.rank($0.value.quality) == targetRank }) {
            return exact.pin
        }
        if let capped = foundEntries.first(where: { DownloadSourceSearch.rank($0.value.quality) <= targetRank }) {
            return capped.pin
        }
        return foundEntries.first?.pin
    }

    private static func checkOfficial(track: Track) async -> (OfficialAvailability, SongURLData?) {
        guard DownloadManager.shared.network.connected else {
            return (.unavailable(String(localized: "无网络")), nil)
        }
        let answer = await PlaybackSourceResolver.official(track)
        if answer.error == nil, answer.data?.freeTrialInfo == nil,
           let data = answer.data, let rawURL = data.url, track.playbackURL(rawURL) != nil {
            let quality = data.resolvedAudioQuality
                ?? data.level.flatMap(AudioQuality.init(rawValue:))
                ?? SettingsManager.shared.preferredPlaybackQuality
            return (.available(quality), data)
        }
        // If the preferred tier (e.g. lossless/Hi-Res) was refused or returned a trial,
        // check whether a standard/high tier is still playable on the official platform.
        if DownloadSourceSearch.rank(SettingsManager.shared.preferredPlaybackQuality) > DownloadSourceSearch.rank(.exhigh),
           let fallback = try? await MusicLibrary.preferredSongURL(id: track.id, quality: .exhigh, alwaysHighest: false),
           fallback.freeTrialInfo == nil,
           let rawURL = fallback.url, track.playbackURL(rawURL) != nil {
            let quality = fallback.resolvedAudioQuality
                ?? fallback.level.flatMap(AudioQuality.init(rawValue:))
                ?? .exhigh
            return (.available(quality), fallback)
        }
        if let error = answer.error {
            return (.unavailable(shortUnavailableLabel(from: PlaybackFailure.describe(error))), nil)
        }
        if answer.data?.freeTrialInfo != nil {
            return (.unavailable(String(localized: "仅试听")), nil)
        }
        if let reason = track.playability(
            privilege: nil,
            isLoggedIn: AccountStore.shared.isLoggedIn,
            vipType: AccountStore.shared.vipType
        ).reason {
            return (.unavailable(shortUnavailableLabel(from: reason)), nil)
        } else if track.platformSong == nil {
            return (.unavailable(shortUnavailableLabel(from: NeteaseRefusal.describe(code: answer.data?.code, fee: answer.data?.fee ?? 0))), nil)
        } else {
            return (.unavailable(String(localized: "不可用")), nil)
        }
    }

    nonisolated private static func shortUnavailableLabel(from reason: String) -> String {
        if reason.contains("试听") { return String(localized: "仅试听") }
        if reason.contains("没有找到") { return String(localized: "未找到") }
        if reason.contains("VIP") || reason.contains("vip") || reason.contains("会员")
            || reason.contains("付费") || reason.contains("购买") || reason.contains("登录") {
            return String(localized: "无权限")
        }
        if reason.contains("版权") || reason.contains("下架") || reason.contains("地区") {
            return String(localized: "无版权")
        }
        if reason.contains("网络") || reason.contains("超时") {
            return String(localized: "无网络")
        }
        return String(localized: "不可用")
    }

    deinit {
        officialTask?.cancel()
        platformTask?.cancel()
    }
}

/// MeloX's AutoMix status: a waveform that keeps pulsing, 混音中, a short
/// progress bar and the percentage, in the quality badge's place.
private struct AutoMixStatusPill: View {
    @ObservedObject var status: AutoMixTransitionStatus

    private var percent: Int { status.percent ?? 0 }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "waveform")
                .font(.system(size: 9, weight: .semibold))
                .modifier(AutoMixWaveformPulse())
            Text("混音中")
                .lineLimit(1)
            AutoMixProgressBar(fraction: Double(percent) / 100)
                .frame(width: 30, height: 3)
            Text(verbatim: "\(percent)%")
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: 24, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.white.opacity(0.86))
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(Capsule().fill(.white.opacity(0.16)))
        .overlay { Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75) }
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, minHeight: 24)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("自动混音中")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("nowPlayingAutoMixStatus")
    }

    private var accessibilityValue: String {
        if let title = status.incomingTitle, !title.isEmpty {
            return String(localized: "正在过渡到\(title)，\(percent)%")
        }
        return "\(percent)%"
    }
}

/// A thin track the same on every OS; the system linear `ProgressView`
/// draws differently on macOS and iPadOS 16.
private struct AutoMixProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white.opacity(0.9))
                    .frame(width: geo.size.width * min(max(fraction, 0), 1))
            }
        }
        .animation(.linear(duration: 0.12), value: fraction)
    }
}

/// The waveform's iterative variable-colour pulse (MeloX); on iPadOS 16,
/// which has no symbol effects, a gentle opacity breath stands in.
private struct AutoMixWaveformPulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content
                .symbolEffect(.variableColor.iterative, options: .repeating.speed(1.2), isActive: !reduceMotion)
        } else {
            content
                .opacity(reduceMotion ? 1 : (dimmed ? 0.35 : 1))
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { dimmed = true }
                }
        }
    }
}

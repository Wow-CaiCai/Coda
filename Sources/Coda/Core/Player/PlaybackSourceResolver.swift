import Foundation

/// Why a track cannot play, in words the listener can act on.
struct PlaybackFailure: Equatable, Sendable {
    /// The track's own platform, named in front of its answer.
    var platform: String?
    /// What the track's own platform answered.
    var official: String?
    /// Why nothing was asked, or what happened when no source answered.
    var reason: String?
    var sources: [AudioSourceResolver.Failure] = []

    /// The song and each thing that was tried, one per line.
    func message(for track: Track) -> String {
        ([String(localized: "《\(track.name)》无法播放")] + lines).joined(separator: "\n")
    }

    var lines: [String] {
        var lines: [String] = []
        if let official { lines.append(platform.map { Self.line($0, official) } ?? official) }
        if let reason { lines.append(reason) }
        if let custom = sources.first(where: { $0.source.isImported }) {
            lines.append(Self.line(custom.source.displayName, custom.reason))
        }
        // Platforms that failed the same way share a line.
        var grouped: [(reason: String, names: [String])] = []
        for failure in sources where !failure.source.isImported {
            if let index = grouped.firstIndex(where: { $0.reason == failure.reason }) {
                grouped[index].names.append(failure.source.displayName)
            } else {
                grouped.append((failure.reason, [failure.source.displayName]))
            }
        }
        lines += grouped.map { Self.line($0.names.joined(separator: "、"), $0.reason) }
        return lines
    }

    private static func line(_ name: String, _ reason: String) -> String {
        // Platform errors often open with the platform's own name.
        reason.hasPrefix(name) ? reason : "\(name)：\(reason)"
    }

    static func describe(_ error: Error) -> String {
        let error = ConnectivityFailure.unwrapped(error)
        if error is CancellationError { return String(localized: "请求被取消") }
        let value = error as NSError
        guard value.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch value.code {
        case NSURLErrorTimedOut: return String(localized: "连接超时")
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
            return String(localized: "没有网络连接")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return String(localized: "找不到服务器（域名解析失败）")
        case NSURLErrorCannotConnectToHost: return String(localized: "无法连接服务器")
        case NSURLErrorNetworkConnectionLost: return String(localized: "网络连接中断")
        case NSURLErrorCancelled: return String(localized: "请求被取消")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid:
            return String(localized: "服务器证书无效")
        case NSURLErrorBadServerResponse: return String(localized: "服务器响应异常")
        default: return value.localizedDescription
        }
    }
}

/// NetEase answers a refused song with a code and the song's fee type.
enum NeteaseRefusal {
    static func describe(code: Int?, fee: Int) -> String {
        switch fee {
        case 1: return String(localized: "VIP 专属，当前账号没有播放权限")
        case 4: return String(localized: "付费专辑，需要购买")
        default: break
        }
        switch code {
        case 404, -110, -105: return String(localized: "无版权或已下架")
        case 301: return String(localized: "需要登录")
        case let code? where code != 200: return String(localized: "播放请求被拒绝（\(code)）")
        default: return String(localized: "没有返回播放地址")
        }
    }
}

/// The one way every platform's track turns into something playable, on both
/// iOS and macOS. `PlaybackSourceMode` decides who is asked: the enabled
/// platforms, the track's own among them (official), the enabled custom
/// sources (third-party), or all of them in one race (automatic), each asked
/// for the expected tier. The platform's preview comes last. Every source
/// that fails leaves a reason.
@MainActor
enum PlaybackSourceResolver {
    struct Official {
        var data: SongURLData?
        var error: Error?

        var isConnectivityFailure: Bool { error.map(ConnectivityFailure.matches) ?? false }
    }

    struct Resolution {
        var url: URL?
        /// The platform's answer, when its stream is the one to play.
        var data: SongURLData?
        var external: ResolvedAudioSource?
        var attemptedSources: Set<AudioSourceID> = []
        var failure: PlaybackFailure
        /// The platform's answer, when it was asked: callers that resolve
        /// again reuse it instead of asking twice.
        var official: Official?

        var isTrial: Bool { external == nil && data?.freeTrialInfo != nil }
    }

    /// The failure shown when no source gave an address.
    static let noSourceFailure = PlaybackFailure(reason: String(localized: "没有可用的音源"))

    /// Once every platform has answered and the best falls short of the
    /// expected tier, how long the custom sources still have to beat it,
    /// rather than the rest of the race's window.
    static let catchUp: TimeInterval = 2.5

    /// Asks the track's own platform.
    static func official(_ track: Track, goal explicitGoal: QualityRace.Goal? = nil) async -> Official {
        let settings = SettingsManager.shared
        let preferSpatial = explicitGoal?.spatial ?? settings.preferSpatialAudio
        let quality = explicitGoal?.wanted ?? settings.preferredPlaybackQuality
        let alwaysHighest = explicitGoal.map { !$0.strict } ?? settings.alwaysHighestAudioQuality
        let trackID = track.id
        do {
            if let explicitGoal, explicitGoal.strict, !explicitGoal.spatial {
                return Official(data: try await MusicLibrary.songURL(ids: [trackID], level: explicitGoal.wanted.rawValue).first)
            }
            // Query the spatial mix and the expected tier concurrently so songs
            // without spatial audio don't pay two sequential network round-trips.
            if preferSpatial, quality != .sky {
                async let spatialTask = try? MusicLibrary.preferredSongURL(
                    id: trackID, quality: .sky, alwaysHighest: false)
                async let preferredTask = MusicLibrary.preferredSongURL(
                    id: trackID, quality: quality, alwaysHighest: alwaysHighest)
                if let spatial = await spatialTask,
                   spatial.resolvedAudioQuality == .sky, spatial.freeTrialInfo == nil, spatial.url?.isEmpty == false {
                    return Official(data: spatial)
                }
                return Official(data: try await preferredTask)
            }
            return Official(data: try await MusicLibrary.preferredSongURL(
                id: trackID, quality: quality, alwaysHighest: alwaysHighest))
        } catch {
            return Official(error: error)
        }
    }

    /// - Parameter official: the platform's answer when the caller already has
    ///   it; pass a failed one to go straight to the other sources.
    ///
    /// Official mode asks every enabled platform at once, the track's own
    /// among them; automatic mode adds the custom sources to the same race;
    /// third-party mode asks only the custom sources. The first answer
    /// serving the expected tier plays (`QualityRace`).
    static func resolve(_ track: Track, official known: Official? = nil,
                        excluding excluded: Set<AudioSourceID> = [],
                        purpose: AudioSourceResolver.Purpose = .playback,
                        goal explicitGoal: QualityRace.Goal? = nil) async -> Resolution {
        await PluginManager.shared.bootstrap()
        if Task.isCancelled {
            return Resolution(failure: PlaybackFailure(platform: platformName(track),
                                                       reason: PlaybackFailure.describe(CancellationError())))
        }
        let goal = explicitGoal ?? QualityRace.Goal.current
        let wanted = goal.wanted
        let mode = SettingsManager.shared.playbackSourceMode
        let start = Date()
        PlaybackDiagnostics.note("resolve start \(PlaybackDiagnostics.name(track)) mode=\(mode.rawValue) wanted=\(wanted.rawValue)"
            + "\(goal.strict ? " strict" : "")\(goal.spatial ? " spatial" : "") "
            + "excluded=\(excluded.map(\.rawValue).sorted()) known=\(known.map { $0.error == nil ? "ok" : "failed" } ?? "none") "
            + "purpose=\(purpose == .playback ? "playback" : "prefetch")")
        var resolution: Resolution
        switch mode {
        case .custom:
            // An encrypted file arrives decrypted (`AudioSourceResolver`).
            resolution = await resolveCustom(track, excluding: excluded, goal: goal)
        case .official:
            resolution = await resolveRace(track, official: known, excluding: excluded.union([.custom]),
                                           purpose: purpose, goal: goal)
        case .auto:
            resolution = await resolveRace(track, official: known, excluding: excluded, purpose: purpose, goal: goal)
        }
        // A platform's own encrypted file (e.g. QQ Music's mflac, Qishui's
        // encrypted MP4, Bodian's mflac): QMC and fast-start Qishui streams
        // decrypt on the fly; non-fast-start Qishui falls back to a local copy.
        var nextExcluded = excluded
        var officialFailed: Official? = known
        if resolution.external == nil, let officialURL = resolution.url, ContentDecryption.isEncrypted(officialURL) {
            do {
                resolution.url = try await ContentDecryption.prepareForPlayback(officialURL)
            } catch {
                let reason = PlaybackFailure.describe(error)
                PlaybackDiagnostics.note("  official decrypt failed: \(reason)")
                resolution.failure.official = reason
                resolution.url = nil
                resolution.data = nil
                officialFailed = Official(error: error)
                if !Task.isCancelled, mode != .custom {
                    if let ownID = AudioSourceID(platform: track.provider) { nextExcluded.insert(ownID) }
                    let retry = await resolveRace(track, official: officialFailed,
                                                  excluding: mode == .official ? nextExcluded.union([.custom]) : nextExcluded,
                                                  purpose: purpose, goal: goal)
                    resolution.failure.sources += retry.failure.sources
                    resolution.attemptedSources.formUnion(retry.attemptedSources)
                    resolution.external = retry.external
                    resolution.url = retry.url
                    resolution.data = retry.data
                }
            }
        }
        // An external source's encrypted file plays from a decrypted copy; one
        // that cannot be decrypted is set aside and remaining sources (including
        // other platforms or the track's own official stream) are tried instead.
        if let external = resolution.external, ContentDecryption.isEncrypted(external.url) {
            do {
                let playable = try await external.playable()
                resolution.external = playable
                resolution.url = playable.url
            } catch {
                let reason = PlaybackFailure.describe(error)
                PlaybackDiagnostics.note("  decrypt failed: \(reason)")
                if let pin = external.pin {
                    await CustomSourceResults.shared.markUnplayable(AudioSourceQuery(track: track), pin)
                }
                resolution.failure.sources.append(.init(source: external.id, reason: reason))
                resolution.external = nil
                resolution.url = nil
                resolution.data = nil
                if !Task.isCancelled {
                    if external.id == .custom {
                        let retry = await AudioSourceResolver.resolve(track, quality: wanted, goal: goal, excluding: nextExcluded)
                        resolution.failure.sources += retry.failures
                        resolution.attemptedSources.formUnion(retry.attemptedSources)
                        if let source = retry.source {
                            resolution.external = source
                            resolution.url = source.url
                        }
                    }
                    if resolution.url == nil, mode != .custom {
                        nextExcluded.insert(external.id)
                        let retry = await resolveRace(track, official: officialFailed,
                                                      excluding: mode == .official ? nextExcluded.union([.custom]) : nextExcluded,
                                                      purpose: purpose, goal: goal)
                        resolution.failure.sources += retry.failure.sources
                        resolution.attemptedSources.formUnion(retry.attemptedSources)
                        if let fallbackExternal = retry.external {
                            if ContentDecryption.isEncrypted(fallbackExternal.url) {
                                do {
                                    let playable = try await fallbackExternal.playable()
                                    resolution.external = playable
                                    resolution.url = playable.url
                                } catch {
                                    let fallbackReason = PlaybackFailure.describe(error)
                                    PlaybackDiagnostics.note("  fallback decrypt failed: \(fallbackReason)")
                                    if let pin = fallbackExternal.pin {
                                        await CustomSourceResults.shared.markUnplayable(AudioSourceQuery(track: track), pin)
                                    }
                                    resolution.failure.sources.append(.init(source: fallbackExternal.id, reason: fallbackReason))
                                }
                            } else {
                                resolution.external = fallbackExternal
                                resolution.url = fallbackExternal.url
                            }
                        } else if let fallbackURL = retry.url {
                            if ContentDecryption.isEncrypted(fallbackURL) {
                                if let playableURL = try? await ContentDecryption.prepareForPlayback(fallbackURL) {
                                    resolution.url = playableURL
                                    resolution.data = retry.data
                                }
                            } else {
                                resolution.url = fallbackURL
                                resolution.data = retry.data
                            }
                        }
                    }
                }
            }
        }
        let chosen: String
        if let external = resolution.external {
            chosen = "\(external.id.rawValue) \(external.quality?.rawValue ?? "?")"
                + (external.pin.map { " pin=\($0.sourceName)/\($0.platform)/\($0.token)" } ?? "")
        } else if resolution.url != nil {
            chosen = resolution.isTrial ? "official trial" : "official \(resolution.data?.level ?? "?")"
        } else {
            chosen = "none"
        }
        PlaybackDiagnostics.note("resolve end \(track.id) -> \(chosen) in \(String(format: "%.1f", Date().timeIntervalSince(start)))s "
            + "attempted=\(resolution.attemptedSources.map(\.rawValue).sorted()) failures=\(resolution.failure.lines)")
        return resolution
    }

    /// Only the custom sources; the platforms are never asked.
    private static func resolveCustom(_ track: Track, excluding excluded: Set<AudioSourceID>,
                                      goal: QualityRace.Goal) async -> Resolution {
        var failure = PlaybackFailure()
        guard await CustomAudioSource().isAvailable() else {
            failure.sources = [.init(source: .custom, reason: CustomSourceDownload.Failure.noSource.localizedDescription)]
            return Resolution(failure: failure)
        }
        let replacement = await AudioSourceResolver.resolve(track, quality: goal.wanted, goal: goal, excluding: excluded)
        failure.sources = replacement.failures
        return Resolution(url: replacement.source?.url, external: replacement.source,
                          attemptedSources: replacement.attemptedSources, failure: failure)
    }

    private enum Candidate: @unchecked Sendable {
        case official(Official)
        case other(AudioSourceID, AudioSourceStream)

        /// An encrypted file plays only once it is downloaded whole. The
        /// custom sources' own race has already waited for a quick one.
        var isSlow: Bool {
            switch self {
            case .official(let value):
                return value.data?.url.flatMap(URL.init(string:)).map(ContentDecryption.requiresWholeFileDecryption) ?? false
            case .other(let id, let stream):
                return id != .custom && ContentDecryption.requiresWholeFileDecryption(stream.url)
            }
        }
    }

    /// Prefers the track's own platform first: if it returns a full stream that
    /// satisfies `goal`, plays it immediately without querying other platforms
    /// or custom sources. Otherwise (failed, trial-only, or below `goal`),
    /// races the other enabled platforms and (unless excluded) custom sources
    /// for a better stream. When the own platform already has a lower-tier full
    /// stream, an external source replaces it only if it delivers a strictly
    /// higher quality tier; ties stay on the own platform.
    ///
    /// The track's own platform is asked only while it is enabled, unless the
    /// caller already has its answer (`known`).
    private static func resolveRace(_ track: Track, official known: Official?, excluding excluded: Set<AudioSourceID>,
                                    purpose: AudioSourceResolver.Purpose, goal: QualityRace.Goal) async -> Resolution {
        let wanted = goal.wanted
        let query = AudioSourceQuery(track: track)
        let settings = SettingsManager.shared
        let preferOwn = settings.preferTrackOwnPlatform
        let disabledPlatforms = settings.disabledAudioPlatforms
        let sourceOrder = settings.audioSourceOrder
        let enabled = await AudioSourceResolver.enabledPlatforms()
        let ownAllowed = !disabledPlatforms.contains(track.provider.rawValue)
            && AudioSourceID(platform: track.provider).map(excluded.contains) != true
            && enabled.contains(track.provider)
        let asksOwnFirst = preferOwn && (known != nil || ownAllowed)
        let raceStart = Date()

        // Step 1: When "prefer track's own platform" is enabled, ask the own platform first.
        var answered = known
        if asksOwnFirst && answered == nil {
            answered = await Self.official(track, goal: goal)
            if Task.isCancelled {
                return Resolution(failure: PlaybackFailure(platform: platformName(track),
                                                           reason: PlaybackFailure.describe(CancellationError())))
            }
        }
        var official = answered ?? Official()
        var officialURL = official.data?.url.flatMap { track.playbackURL($0) }
        var officialFullStream = officialURL != nil && official.data?.freeTrialInfo == nil
        var officialQuality = officialFullStream
            ? (official.data?.resolvedAudioQuality?.rawValue ?? official.data?.level).flatMap(AudioQuality.init(rawValue:))
            : nil
        if asksOwnFirst {
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(raceStart))
            if officialFullStream {
                PlaybackDiagnostics.note("  official found \(officialQuality?.rawValue ?? "?") at \(elapsed)s")
            } else {
                let failReason = reason(official, url: officialURL, track: track) ?? ""
                PlaybackDiagnostics.note("  official failed at \(elapsed)s: \(failReason)")
            }
        }
        var failure = PlaybackFailure(platform: platformName(track),
                                      official: answered.flatMap { reason($0, url: officialURL, track: track) })

        // If "prefer track's own platform" is enabled and it already satisfies the full
        // playback goal (including spatial or strict extended tier), play it immediately
        // without querying other platforms or custom sources.
        if asksOwnFirst && officialFullStream && goal.meets(officialQuality) {
            PlaybackDiagnostics.note("  race winner=official (own platform satisfied goal)")
            return Resolution(url: officialURL, data: official.data, attemptedSources: [],
                              failure: failure, official: answered)
        }

        // Step 2: Race all enabled sources in the user's unified priority order.
        // When `preferOwn` is off, the track's own platform participates in the same race.
        struct RaceItem: Sendable {
            let key: String
            let id: AudioSourceID?
            let name: String
            let isOfficialPlatform: Bool
            let run: @Sendable () async -> QualityRace.Answer<Candidate>
        }

        let window = (asksOwnFirst && officialFullStream)
            ? catchUp
            : (goal.spatial ? QualityRace.spatialWindow : QualityRace.window)
        let deadline = QualityRace.Deadline(after: window)

        var raceItems: [RaceItem] = []

        if !asksOwnFirst && (known != nil || ownAllowed) {
            let ownKey = AudioSourcePreferenceKey.platform(track.provider)
            let preKnown = known
            raceItems.append(RaceItem(
                key: ownKey,
                id: AudioSourceID(platform: track.provider),
                name: "official:\(track.provider.rawValue)",
                isOfficialPlatform: true,
                run: {
                    let result: Official
                    if let preKnown {
                        result = preKnown
                    } else {
                        result = await Self.official(track, goal: goal)
                    }
                    let url = result.data?.url.flatMap { track.playbackURL($0) }
                    let isFull = url != nil && result.data?.freeTrialInfo == nil
                    if isFull {
                        let q = (result.data?.resolvedAudioQuality?.rawValue ?? result.data?.level).flatMap(AudioQuality.init(rawValue:))
                        return .found(.official(result), q)
                    }
                    let failReason = await MainActor.run { reason(result, url: url, track: track) ?? String(localized: "没有返回播放地址") }
                    return .failed(failReason, .official(result))
                }
            ))
        }

        let others = await AudioSourceResolver.platformCandidates(query, excluding: excluded, purpose: purpose)
        for source in others {
            let key = source.id.platform.map(AudioSourcePreferenceKey.platform) ?? source.id.rawValue
            raceItems.append(RaceItem(
                key: key,
                id: source.id,
                name: source.id.rawValue,
                isOfficialPlatform: true,
                run: {
                    switch await AudioSourceResolver.attempt(source, query: query, quality: wanted,
                                                             timeout: AudioSourceResolver.timeout(for: source.id)) {
                    case .found(let stream): return .found(.other(source.id, stream), stream.quality)
                    case .failed(let reason): return .failed(reason, nil)
                    }
                }
            ))
        }

        let custom = CustomAudioSource()
        let enabledScripts = excluded.contains(.custom) ? [] : CustomSourceStore.shared.enabledSources
        for script in enabledScripts {
            let scriptID = script.id
            let scriptName = script.name
            raceItems.append(RaceItem(
                key: AudioSourcePreferenceKey.custom(scriptID),
                id: .custom,
                name: "custom:\(scriptName)",
                isOfficialPlatform: false,
                run: {
                    do {
                        let stream = try await AudioSourceResolver.withTimeout(AudioSourceResolver.importedTimeout) {
                            try await custom.resolve(query, goal: goal, store: .shared, scriptID: scriptID, within: deadline)
                        }
                        guard let stream else { return .failed(AudioSourceMiss.noMatch.localizedDescription, nil) }
                        return .found(.other(.custom, stream), stream.quality)
                    } catch {
                        return .failed(PlaybackFailure.describe(error), nil)
                    }
                }
            ))
        }

        // Order all race items strictly according to the user's unified priority list
        // (preserving relative default order for items not explicitly ordered).
        let orderedItems = raceItems.enumerated().sorted { lhs, rhs in
            let lr = AudioSourcePreferenceKey.rank(for: lhs.element.key, order: sourceOrder)
            let rr = AudioSourcePreferenceKey.rank(for: rhs.element.key, order: sourceOrder)
            return lr != rr ? lr < rr : lhs.offset < rhs.offset
        }.map(\.element)

        guard !orderedItems.isEmpty else {
            if officialFullStream || officialURL != nil {
                return Resolution(url: officialURL, data: official.data, attemptedSources: [],
                                  failure: failure, official: answered)
            }
            return Resolution(failure: asksOwnFirst ? failure : noSourceFailure, official: answered)
        }

        let names = orderedItems.map(\.name)
        let timed: [@Sendable () async -> QualityRace.Answer<Candidate>] = orderedItems.map { item in
            {
                let answer = await item.run()
                let elapsed = String(format: "%.1f", Date().timeIntervalSince(raceStart))
                switch answer {
                case .found(_, let quality): PlaybackDiagnostics.note("  \(item.name) found \(quality?.rawValue ?? "?") at \(elapsed)s")
                case .failed(let reason, _): PlaybackDiagnostics.note("  \(item.name) failed at \(elapsed)s: \(reason)")
                }
                return answer
            }
        }
        let officialIndices = Set(orderedItems.indices.filter { orderedItems[$0].isOfficialPlatform })
        let hasCustom = orderedItems.contains { !$0.isOfficialPlatform }
        let (winner, answers) = await QualityRace.run(
            timed,
            goal: goal,
            deadline: deadline,
            catchUp: (!officialIndices.isEmpty && hasCustom) ? (officialIndices.count, catchUp) : nil,
            catchUpIndices: (!officialIndices.isEmpty && hasCustom) ? officialIndices : nil,
            priorityGrace: orderedItems.count > 1 ? QualityRace.defaultPriorityGrace : 0,
            isSlow: { $0.isSlow }
        )
        PlaybackDiagnostics.note("  race winner=\(winner.map { names[$0] } ?? "none") unanswered=\(answers.indices.filter { answers[$0] == nil }.map { names[$0] })")

        // Only sources that failed, and the one that plays, count as tried: a
        // source that answered but lost the race is still there if the
        // winner's stream will not play.
        var attempted = Set<AudioSourceID>()
        var customFailureReasons: [String] = []
        var customTotalCount = 0
        var customFailedCount = 0
        for (index, item) in orderedItems.enumerated() {
            if item.id == .custom { customTotalCount += 1 }
            guard let answer = answers[index] else { continue }
            switch answer {
            case .found(.official(let racedOfficial), _):
                answered = racedOfficial
            case .found:
                break
            case .failed(let reason, let payload):
                if case .official(let racedOfficial)? = payload {
                    answered = racedOfficial
                    official = racedOfficial
                    officialURL = racedOfficial.data?.url.flatMap { track.playbackURL($0) }
                    officialFullStream = officialURL != nil && racedOfficial.data?.freeTrialInfo == nil
                    failure.official = Self.reason(racedOfficial, url: officialURL, track: track)
                } else if item.id == .custom {
                    customFailedCount += 1
                    customFailureReasons.append(reason)
                } else if let id = item.id {
                    attempted.insert(id)
                    failure.sources.append(.init(source: id, reason: reason))
                }
            }
        }
        if customTotalCount > 0, customFailedCount == customTotalCount {
            attempted.insert(.custom)
            if !customFailureReasons.isEmpty {
                failure.sources.append(.init(source: .custom, reason: customFailureReasons.prefix(3).joined(separator: "；")))
            }
        }

        if let winner, case .found(let candidate, let served)? = answers[winner] {
            switch candidate {
            case .official(let racedOfficial):
                let url = racedOfficial.data?.url.flatMap { track.playbackURL($0) }
                return Resolution(url: url, data: racedOfficial.data, attemptedSources: attempted,
                                  failure: failure, official: racedOfficial)
            case .other(let id, let stream):
                // Keep the track's own full stream (when preferOwn ran Step 1) unless
                // the external source delivers strictly higher quality.
                if !officialFullStream || qualityTierRank(served, goal: goal) > qualityTierRank(officialQuality, goal: goal) {
                    attempted.insert(id)
                    return Resolution(url: stream.url, external: ResolvedAudioSource(id: id, stream: stream),
                                      attemptedSources: attempted, failure: failure, official: answered)
                }
                PlaybackDiagnostics.note("  keeping official (\(officialQuality?.rawValue ?? "?")) over \(id.rawValue) (\(served?.rawValue ?? "?"))")
            }
        }
        if officialFullStream {
            return Resolution(url: officialURL, data: official.data, attemptedSources: attempted,
                              failure: failure, official: answered)
        }
        // None has a full stream: the platform's preview, if it gave one.
        return Resolution(url: officialURL, data: officialURL == nil ? nil : official.data,
                          attemptedSources: attempted, failure: failure, official: answered)
    }

    private static func qualityTierRank(_ served: AudioQuality?, goal: QualityRace.Goal) -> Int {
        if goal.meets(served) { return 300 }
        if goal.meetsTier(served) { return 100 + (served.map(DownloadSourceSearch.rank) ?? 0) }
        return served.map(DownloadSourceSearch.rank) ?? -1
    }

    static func platformName(_ track: Track) -> String {
        (track.platformSong.flatMap { MusicProvider(rawValue: $0.source.rawValue) } ?? .netease).name
    }

    private static func reason(_ official: Official, url: URL?, track: Track) -> String? {
        if let error = official.error { return PlaybackFailure.describe(error) }
        if official.data?.freeTrialInfo != nil { return String(localized: "仅提供试听片段") }
        guard url == nil else { return nil }
        if let reason = track.playability(privilege: nil, isLoggedIn: AccountStore.shared.isLoggedIn,
                                          vipType: AccountStore.shared.vipType).reason { return reason }
        if track.platformSong == nil {
            return NeteaseRefusal.describe(code: official.data?.code, fee: official.data?.fee ?? 0)
        }
        return String(localized: "没有返回播放地址")
    }
}

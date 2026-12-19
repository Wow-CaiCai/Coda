import AVFoundation
import CoreML
import CVocalRingBuffer
import Foundation
#if os(iOS)
import UIKit
#endif

/// Coordinates Apple Music Sing-style vocal separation state across the UI,
/// `VocalModelManager`, `VocalSeparationPipeline`, and `PlayerService`.
/// Compatible with iOS 16+ / macOS 15+ via `ObservableObject`.
@MainActor
final class SingModeController: ObservableObject {
    static let shared = SingModeController()

    enum RuntimeStatus: Equatable {
        case inactive
        /// Pre-inferring the initial ~0.5s window before smooth 50ms crossfade-in.
        case preparing
        /// Real-time separated mix is actively blending in the audio render thread.
        case active
        /// Track is not cached/downloaded locally; button is disabled and audio stays Bypass.
        case unavailable
        case error(String)
    }

    /// Whether the user has toggled Apple Music Sing mode ON. Persists across cached track changes.
    @Published var isSingModeEnabled: Bool = false {
        didSet {
            guard oldValue != isSingModeEnabled else { return }
            if isSingModeEnabled {
                activateForCurrentTrack(isColdStart: true)
            } else {
                teardownPipeline(clearUserIntent: false)
                isDraggingSlider = false
            }
        }
    }

    /// Vertical vocal-volume slider position in `0.0 ... 1.0`.
    /// Default `0.25` maps to ~`-19.5 dB` vocal level (Apple Music Sing default feel).
    /// `0.0` maps to `-26 dB` (~5% faint vocal bed); `1.0` maps to `0 dB` (100% lossless original).
    @Published var sliderValue: Double = 0.25 {
        didSet {
            let clamped = min(max(sliderValue, 0), 1)
            if clamped != sliderValue {
                sliderValue = clamped
                return
            }
            pipeline?.setTargetVocalGain(Self.linearGain(forSliderValue: clamped))
        }
    }

    /// True while the user's finger/pointer is actively dragging the vocal volume slider.
    @Published var isDraggingSlider: Bool = false

    @Published private(set) var status: RuntimeStatus = .inactive

    /// True only when the current track has a complete local downloaded or cached file on disk.
    @Published private(set) var isCurrentTrackCached: Bool = false

    /// Visible in Now Playing lyrics view only when the Labs toggle is enabled AND a model is ready.
    var isControlVisible: Bool {
        SettingsManager.shared.vocalSeparationEnabled && VocalModelManager.shared.isReady
    }

    /// In Apple Music Sing, the vertical slider is visible directly above the mic button whenever
    /// Sing mode is ON and the current track is locally cached/downloaded.
    var isSliderVisible: Bool {
        isSingModeEnabled && isCurrentTrackCached
    }

    /// URL of the currently playing song's active stem cache file (spared when clearing temporary files).
    var activeStemCacheURL: URL? {
        pipeline?.activeStemCacheURL
    }

    private weak var playerService: PlayerService?
    private var pipeline: VocalSeparationPipeline?
    private var activeSourceURL: URL?
    private var activationToken: UInt64 = 0
    private var activationTask: Task<Void, Never>?

    /// Cached compiled CoreML model reused across track changes and quick ON/OFF toggles
    /// to avoid paying repeated ANE weight-mapping overhead (~200-500ms).
    private var cachedModelURL: URL?
    private var cachedModel: MLModel?
    #if os(iOS)
    private var memoryWarningObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    #endif

    private init() {
        #if os(iOS)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isSingModeEnabled || self.pipeline?.isUsingCompletedCache == true {
                    self.evictCachedModel()
                }
            }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isSingModeEnabled || self.pipeline?.isUsingCompletedCache == true {
                    self.evictCachedModel()
                }
            }
        }
        #endif
    }

    func bind(playerService: PlayerService) {
        self.playerService = playerService
        refreshCurrentTrackAvailability()
    }

    /// Logarithmic perceptual dB mapping from slider `[0.0, 1.0]` to linear gain.
    /// - `0.0` -> `-26.0 dB` (~0.0501, retains faint vocal bed so mix never feels hollow)
    /// - `1.0` -> `0.0 dB` (`1.0`, triggers 100% lossless original bypass in C mixer)
    static func linearGain(forSliderValue value: Double) -> Float {
        let clamped = min(max(value, 0), 1)
        if clamped >= 0.999 { return 1.0 }
        let dB = -26.0 + 26.0 * clamped
        return Float(pow(10.0, dB / 20.0))
    }

    // MARK: - User Actions

    /// Apple Music Sing mic button action: toggles ON/OFF (only enabled on cached/downloaded tracks).
    /// Resets vocal level to the default karaoke balance (`0.25`) if it was previously dragged to 100% to exit.
    func toggleSingMode() {
        guard isControlVisible, isCurrentTrackCached else { return }
        if !isSingModeEnabled {
            if sliderValue >= 0.90 {
                sliderValue = 0.25
            }
            isSingModeEnabled = true
        } else {
            isSingModeEnabled = false
        }
    }

    /// Exits Sing mode cleanly when the user drags the vocal slider all the way to maximum (100%).
    /// Keeps `sliderValue` intact during the collapse transition so the white fill doesn't jump;
    /// `toggleSingMode()` resets it back to `0.25` on the next activation.
    func exitSingModeFromMaxSlider() {
        isDraggingSlider = false
        isSingModeEnabled = false
    }

    /// Called by `SettingsManager` when the Labs toggle changes or by `VocalModelManager` when model state changes.
    func handleModelAvailabilityChanged() {
        if cachedModelURL != VocalModelManager.shared.compiledModelURL {
            evictCachedModel()
        }
        objectWillChange.send()
        if !isControlVisible {
            if isSingModeEnabled {
                isSingModeEnabled = false
            } else {
                teardownPipeline(clearUserIntent: false)
            }
        }
    }

    func disableForModelRemoval() {
        isSingModeEnabled = false
        isDraggingSlider = false
        teardownPipeline(clearUserIntent: true)
        evictCachedModel()
    }

    private func evictCachedModel() {
        cachedModel = nil
        cachedModelURL = nil
    }

    // MARK: - PlayerService Lifecycle Hooks

    func handleTrackChanged() {
        teardownPipeline(clearUserIntent: false)
        refreshCurrentTrackAvailability()
        guard isSingModeEnabled, isControlVisible else { return }
        activateForCurrentTrack(isColdStart: false)
    }

    func handlePlaybackStoppedOrCleared() {
        teardownPipeline(clearUserIntent: false)
        refreshCurrentTrackAvailability()
    }

    func handleLocalCacheCompleted(fileURL: URL) {
        refreshCurrentTrackAvailability()
        guard isSingModeEnabled, isControlVisible else { return }
        guard pipeline == nil || activeSourceURL != fileURL else { return }
        activate(withLocalFileURL: fileURL, isColdStart: true)
    }

    /// Called when `PlayerService.seek(to:)` starts: immediately pauses & resets the ring buffer
    /// so stale pre-seek render callbacks cannot drain newly buffered post-seek frames.
    func handleSeekStarted() {
        guard isSingModeEnabled else { return }
        pipeline?.beginSeekPause()
        if pipeline != nil {
            status = .preparing
        }
    }

    /// Called once `AudioPlayer` finishes seeking and settles at the new `seekTime`/`framesPlayed`.
    func handleSeekCompleted() {
        guard isSingModeEnabled, let player = playerService else { return }
        if let pipeline {
            pipeline.handleSeekCompleted(atStreamFrame: player.activePlayedFrames)
        } else if let localURL = player.currentCompleteLocalAudioURL {
            activate(withLocalFileURL: localURL, isColdStart: true)
        }
    }

    // MARK: - Activation & Teardown

    private func refreshCurrentTrackAvailability() {
        let cached = playerService?.currentCompleteLocalAudioURL != nil
        if isCurrentTrackCached != cached {
            isCurrentTrackCached = cached
        }
    }

    private func activateForCurrentTrack(isColdStart: Bool) {
        refreshCurrentTrackAvailability()
        guard isControlVisible, let player = playerService else {
            teardownPipeline(clearUserIntent: false)
            return
        }

        if let localURL = player.currentCompleteLocalAudioURL {
            activate(withLocalFileURL: localURL, isColdStart: isColdStart)
        } else {
            teardownPipeline(clearUserIntent: false)
            status = .unavailable
        }
    }

    private func activate(withLocalFileURL fileURL: URL, isColdStart: Bool) {
        guard let player = playerService,
              let compiledURL = VocalModelManager.shared.compiledModelURL,
              let spec = VocalModelManager.shared.installedSpec else {
            status = .inactive
            return
        }

        // Prevent dual-deck AutoMix hand-over conflicts while vocal separation is running
        player.cancelAutoMixForVocalSeparation()
        AudioOutputLatency.refreshAsync()

        teardownPipeline(clearUserIntent: false)
        status = .preparing

        activationToken &+= 1
        let token = activationToken
        let outputRate = player.activeOutputSampleRate
        let currentFrame = player.activePlayedFrames
        let initialGain = Self.linearGain(forSliderValue: sliderValue)
        let reusableModel: MLModel? = (cachedModelURL == compiledURL) ? cachedModel : nil

        activationTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let hasCompletedCache = VocalStemCache.hasCompletedCache(
                    for: fileURL,
                    modelVersion: spec.version,
                    sampleRate: spec.sampleRate
                )
                let modelToUse: MLModel?
                if hasCompletedCache {
                    // Whole-track stem cache already exists on disk: skip loading CoreML weights.
                    modelToUse = nil
                } else if let reusableModel {
                    modelToUse = reusableModel
                } else {
                    // Strictly CPU + Neural Engine: NEVER GPU (prevents iOS background crash
                    // kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted).
                    let config = MLModelConfiguration()
                    config.computeUnits = .cpuAndNeuralEngine
                    modelToUse = try MLModel(contentsOf: compiledURL, configuration: config)
                }

                try Task.checkCancellation()

                var resolvedModel = modelToUse
                let newPipeline: VocalSeparationPipeline
                do {
                    newPipeline = try VocalSeparationPipeline(
                        sourceURL: fileURL,
                        model: resolvedModel,
                        spec: spec,
                        outputSampleRate: outputRate,
                        initialVocalGain: initialGain
                    )
                } catch VocalSeparationPipeline.PipelineError.failedToLoadModel(_) where hasCompletedCache && resolvedModel == nil {
                    try Task.checkCancellation()
                    // Rare fallback if header check passed but totalFrames changed on disk.
                    let fallbackModel: MLModel
                    if let reusableModel {
                        fallbackModel = reusableModel
                    } else {
                        let config = MLModelConfiguration()
                        config.computeUnits = .cpuAndNeuralEngine
                        fallbackModel = try MLModel(contentsOf: compiledURL, configuration: config)
                    }
                    try Task.checkCancellation()
                    resolvedModel = fallbackModel
                    newPipeline = try VocalSeparationPipeline(
                        sourceURL: fileURL,
                        model: fallbackModel,
                        spec: spec,
                        outputSampleRate: outputRate,
                        initialVocalGain: initialGain
                    )
                }

                let modelToCache = resolvedModel
                await MainActor.run { [weak self] in
                    guard let self,
                          self.activationToken == token,
                          self.isSingModeEnabled,
                          self.isControlVisible,
                          self.playerService?.currentCompleteLocalAudioURL == fileURL else {
                        newPipeline.stop()
                        return
                    }

                    if let modelToCache {
                        self.cachedModelURL = compiledURL
                        self.cachedModel = modelToCache
                    }
                    self.activationTask = nil

                    newPipeline.onStatusChange = { [weak self] isActive, errorMessage in
                        Task { @MainActor [weak self] in
                            guard let self, self.pipeline === newPipeline else { return }
                            if let errorMessage {
                                self.status = .error(errorMessage)
                            } else if isActive {
                                self.status = .active
                            }
                        }
                    }
                    self.pipeline = newPipeline
                    self.activeSourceURL = fileURL
                    self.playerService?.attachVocalRingBuffer(newPipeline.rawRingBufferPointer)
                    let liveFrame = self.playerService?.activePlayedFrames ?? currentFrame
                    // Always calibrate encoder delay on mid-song start so AudioPlayer & AVAudioFile align 0-sample.
                    newPipeline.start(fromStreamFrame: liveFrame, isColdStart: isColdStart || liveFrame > 0)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.activationToken == token else { return }
                    self.activationTask = nil
                    self.status = .error(error.localizedDescription)
                }
            }
        }
    }

    private func teardownPipeline(clearUserIntent: Bool) {
        activationToken &+= 1
        activationTask?.cancel()
        activationTask = nil

        playerService?.detachVocalRingBuffer()
        if let dyingPipeline = pipeline {
            dyingPipeline.stop()
            pipeline = nil
            // Wait off the main thread for a 2-epoch RCU quiescent point so no in-flight
            // render callback can still observe the detached C ring buffer before ARC
            // releases `dyingPipeline` (whose `deinit` destroys it).
            DispatchQueue.global(qos: .utility).async {
                withExtendedLifetime(dyingPipeline) {
                    vocal_render_wait_quiescent()
                }
            }
        }
        activeSourceURL = nil
        if clearUserIntent || !isSingModeEnabled {
            status = .inactive
        }
    }
}

import AVFoundation
import CoreML
import CVocalRingBuffer
import Foundation
#if os(iOS)
import UIKit
#endif

/// Serializes `MLModel` loading and holds at most one compiled vocal-separation
/// model instance process-wide so rapid track skips never load duplicate 350–500 MB
/// CoreML/ANE workspaces in parallel.
private actor VocalModelStore {
    private var loadedURL: URL?
    private var loadedModel: MLModel?
    private var inflightURL: URL?
    private var inflightTask: Task<MLModel, Error>?

    func model(for compiledURL: URL) async throws -> MLModel {
        if loadedURL == compiledURL, let loadedModel {
            return loadedModel
        }
        if inflightURL == compiledURL, let inflightTask {
            return try await inflightTask.value
        }
        // Release any previous model before loading a different URL.
        loadedModel = nil
        loadedURL = nil
        let previousTask = inflightTask
        loadGeneration &+= 1
        let gen = loadGeneration
        inflightURL = compiledURL
        let task = Task.detached(priority: .userInitiated) { () throws -> MLModel in
            _ = try? await previousTask?.value
            // Strictly CPU + Neural Engine: NEVER GPU (prevents iOS background crash
            // kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted).
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            return try MLModel(contentsOf: compiledURL, configuration: config)
        }
        inflightTask = task
        do {
            let model = try await task.value
            if loadGeneration == gen && inflightURL == compiledURL {
                loadedURL = compiledURL
                loadedModel = model
                inflightTask = nil
                inflightURL = nil
            }
            return model
        } catch {
            if loadGeneration == gen && inflightURL == compiledURL {
                inflightTask = nil
                inflightURL = nil
            }
            throw error
        }
    }

    private var loadGeneration: UInt64 = 0

    func evict(unlessMatching url: URL? = nil) {
        if let url, loadedURL == url { return }
        loadGeneration &+= 1
        loadedModel = nil
        loadedURL = nil
        inflightTask = nil
        inflightURL = nil
    }
}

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
    /// Turning Sing mode ON/OFF directly controls the real-time vocal separation feature lifecycle.
    @Published var isSingModeEnabled: Bool = false {
        didSet {
            guard oldValue != isSingModeEnabled else { return }
            RunLog.setting("实时人声分离", oldValue, isSingModeEnabled)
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

    /// Whether the real-time vocal separation toggle is enabled in Labs settings.
    var isFeatureEnabled: Bool {
        SettingsManager.shared.vocalSeparationEnabled
    }

    /// Whether an on-device vocal-separation model is installed and compiled.
    var isModelReady: Bool {
        VocalModelManager.shared.isReady
    }

    /// In Apple Music Sing, the vertical slider is visible directly above the mic button whenever
    /// the Labs toggle is ON, Sing mode is ON, a model is installed, and the current track is locally cached/downloaded.
    var isSliderVisible: Bool {
        isFeatureEnabled && isSingModeEnabled && isModelReady && isCurrentTrackCached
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

    /// Serialized, single-instance CoreML model cache reused across track changes so
    /// rapid skips never overlap multiple `MLModel` loads or thrash ANE workspaces.
    private let modelStore = VocalModelStore()
    private var idleEvictionTask: Task<Void, Never>?
    #if os(iOS)
    private var memoryWarningObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    #else
    private var memoryPressureSource: DispatchSourceMemoryPressure?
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
                self.pipeline?.setBackgrounded(true)
                if !self.isSingModeEnabled || self.pipeline?.isUsingCompletedCache == true {
                    self.evictCachedModel()
                }
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pipeline?.setBackgrounded(false)
            }
        }
        #else
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.isSingModeEnabled || self.pipeline == nil || self.pipeline?.isUsingCompletedCache == true {
                    self.evictCachedModel()
                }
            }
        }
        source.resume()
        memoryPressureSource = source
        #endif
    }

    func bind(playerService: PlayerService) {
        self.playerService = playerService
        refreshCurrentTrackAvailability()
    }

    /// Logarithmic perceptual dB mapping from slider `[0.0, 1.0]` to linear gain.
    /// - `0.0` -> `-26.0 dB` (~0.0501, retains faint vocal bed so mix never feels hollow)
    /// - `1.0` -> `0.0 dB` (`1.0`, triggers 100% lossless original bypass in C mixer)
    nonisolated static func linearGain(forSliderValue value: Double) -> Float {
        let clamped = min(max(value, 0), 1)
        if clamped >= 0.999 { return 1.0 }
        let dB = -26.0 + 26.0 * clamped
        return Float(pow(10.0, dB / 20.0))
    }

    // MARK: - User Actions

    /// Apple Music Sing mic button action: toggles ON/OFF (only enabled on cached/downloaded tracks).
    /// Resets vocal level to the default karaoke balance (`0.25`) if it was previously dragged to 100% to exit.
    func toggleSingMode() {
        guard isFeatureEnabled, isModelReady, isCurrentTrackCached else { return }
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
        let currentURL = VocalModelManager.shared.compiledModelURL
        Task { await modelStore.evict(unlessMatching: currentURL) }
        objectWillChange.send()
        if !isFeatureEnabled || !isModelReady {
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
        idleEvictionTask?.cancel()
        idleEvictionTask = nil
        let store = modelStore
        Task { await store.evict() }
    }

    /// Releases the CoreML model + ANE/Espresso workspace once Sing mode is turned off,
    /// playback stops, or a completed-cache track finishes precomputing.
    private func scheduleIdleModelEviction(after delay: Duration = .seconds(5)) {
        idleEvictionTask?.cancel()
        idleEvictionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            if !self.isSingModeEnabled || self.pipeline == nil || self.pipeline?.isUsingCompletedCache == true {
                self.evictCachedModel()
            }
        }
    }

    // MARK: - PlayerService Lifecycle Hooks

    func handleTrackChanged() {
        teardownPipeline(clearUserIntent: false)
        refreshCurrentTrackAvailability()
        guard isFeatureEnabled, isSingModeEnabled, isModelReady else { return }
        activateForCurrentTrack(isColdStart: false)
    }

    func handlePlaybackStoppedOrCleared() {
        teardownPipeline(clearUserIntent: false)
        refreshCurrentTrackAvailability()
        scheduleIdleModelEviction()
    }

    func handleLocalCacheCompleted(fileURL: URL) {
        refreshCurrentTrackAvailability()
        guard isFeatureEnabled, isSingModeEnabled, isModelReady else { return }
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
        guard isFeatureEnabled, isModelReady, let player = playerService else {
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

        idleEvictionTask?.cancel()
        idleEvictionTask = nil
        teardownPipeline(clearUserIntent: false)
        status = .preparing

        activationToken &+= 1
        let token = activationToken
        let outputRate = player.activeOutputSampleRate
        let currentFrame = player.activePlayedFrames
        let initialGain = Self.linearGain(forSliderValue: sliderValue)
        let store = modelStore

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
                } else {
                    modelToUse = try await store.model(for: compiledURL)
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
                    let fallbackModel = try await store.model(for: compiledURL)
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

                let hadLoadedModel = resolvedModel != nil
                await MainActor.run { [weak self] in
                    guard let self,
                          self.activationToken == token,
                          self.isFeatureEnabled,
                          self.isSingModeEnabled,
                          self.isModelReady,
                          self.playerService?.currentCompleteLocalAudioURL == fileURL else {
                        newPipeline.stop()
                        return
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
                    newPipeline.onModelReleased = { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.pipeline === newPipeline else { return }
                            // Keep a short window to reuse the model across rapid track skips,
                            // then release the ~300 MB CoreML/ANE workspace while the rest of
                            // the song streams from its completed disk stem cache.
                            self.scheduleIdleModelEviction(after: self.isSingModeEnabled ? .seconds(8) : .seconds(3))
                        }
                    }
                    self.pipeline = newPipeline
                    self.activeSourceURL = fileURL
                    #if os(iOS)
                    newPipeline.setBackgrounded(UIApplication.shared.applicationState == .background)
                    #endif
                    self.playerService?.attachVocalRingBuffer(newPipeline.rawRingBufferPointer)
                    let liveFrame = self.playerService?.activePlayedFrames ?? currentFrame
                    // Always calibrate encoder delay on mid-song start so AudioPlayer & AVAudioFile align 0-sample.
                    newPipeline.start(fromStreamFrame: liveFrame, isColdStart: isColdStart || liveFrame > 0)
                    if !hadLoadedModel, newPipeline.isUsingCompletedCache {
                        self.scheduleIdleModelEviction(after: self.isSingModeEnabled ? .seconds(8) : .seconds(3))
                    }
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
        if !isSingModeEnabled {
            scheduleIdleModelEviction(after: .seconds(3))
        }
    }
}

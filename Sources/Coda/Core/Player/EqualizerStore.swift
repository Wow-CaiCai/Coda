import AVFoundation
import Combine
import Foundation

enum EqualizerMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case threeBand
    case tenBand

    var id: String { rawValue }

    var title: String {
        switch self {
        case .threeBand: String(localized: "3 段")
        case .tenBand: String(localized: "10 段")
        }
    }
}

enum EqualizerReverbPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case off
    case smallRoom
    case mediumHall
    case largeHall
    case cathedral
    case plate
    case wideSpace

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: String(localized: "关闭")
        case .smallRoom: String(localized: "小房间")
        case .mediumHall: String(localized: "大厅")
        case .largeHall: String(localized: "音乐厅")
        case .cathedral: String(localized: "教堂")
        case .plate: String(localized: "板式混响")
        case .wideSpace: String(localized: "宽广空间")
        }
    }
}

struct EqualizerPreset: Identifiable, Equatable, Codable, Sendable {
    let id: String
    var name: String
    var gains: [Float]
    let isBuiltIn: Bool
    /// Optional manual pre-amp override saved with a custom preset.
    /// `nil` means automatic anti-clipping compensation derived from `gains`.
    var preampGain: Float? = nil

    static let flatID = "builtin.flat"

    /// Built-in 10-band presets using `jiajia2222/Moumusic`'s tuned curves.
    static let builtIn: [EqualizerPreset] = [
        EqualizerPreset(id: flatID, name: String(localized: "平坦"), gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0], isBuiltIn: true),
        EqualizerPreset(id: "builtin.pop", name: String(localized: "流行"), gains: [2, 2, 1, 0, 2, 3, 2, 1, 2, 2], isBuiltIn: true),
        EqualizerPreset(id: "builtin.rock", name: String(localized: "摇滚"), gains: [5, 4, 2, -1, -2, 1, 3, 4, 5, 4], isBuiltIn: true),
        EqualizerPreset(id: "builtin.vocal", name: String(localized: "人声"), gains: [-2, -1, 0, 2, 4, 4, 3, 2, 0, -1], isBuiltIn: true),
        EqualizerPreset(id: "builtin.bass", name: String(localized: "重低音"), gains: [6, 5, 3, 1, 0, 0, -1, -1, 0, 0], isBuiltIn: true),
        EqualizerPreset(id: "builtin.classical", name: String(localized: "古典"), gains: [3, 2, 1, 0, 0, 1, 2, 3, 4, 4], isBuiltIn: true),
        EqualizerPreset(id: "builtin.electronic", name: String(localized: "电子"), gains: [5, 4, 1, -2, -1, 2, 4, 3, 5, 4], isBuiltIn: true),
        EqualizerPreset(id: "builtin.jazz", name: String(localized: "爵士"), gains: [3, 2, 1, 2, -1, -1, 0, 2, 3, 3], isBuiltIn: true),
    ]
}

struct EqualizerOutputState: Equatable, Sendable {
    let isEQEnabled: Bool
    let bandGains: [Double]
    let preampGain: Double
    let reverbPreset: EqualizerReverbPreset
    let reverbMix: Float

    var hasActiveEffect: Bool {
        isEQEnabled || (reverbPreset != .off && reverbMix > 0.5)
    }

    static let bypassed = EqualizerOutputState(
        isEQEnabled: false,
        bandGains: Array(repeating: 0, count: EqualizerStore.bandCount),
        preampGain: 0,
        reverbPreset: .off,
        reverbMix: 0
    )
}

/// Hybrid equalizer state combining Coda's full feature set (3/10-band toggle,
/// custom-first presets, per-preset auto + manual pre-amp, spatial reverb) with
/// `jiajia2222/Moumusic`'s hand-written 10-band peaking biquad DSP processor.
@MainActor
final class EqualizerStore: ObservableObject {
    static let shared = EqualizerStore()

    nonisolated static let bandCount = 10
    nonisolated static let bandFrequencies: [Double] = [31, 62, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    nonisolated static let frequencyLabels: [String] = ["31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    nonisolated static let threeBandLabels: [String] = ["低音", "中音", "高音"]
    nonisolated static let gainRange: ClosedRange<Float> = -12...12
    nonisolated static let preampRange: ClosedRange<Float> = -12...0
    nonisolated static let reverbMixRange: ClosedRange<Float> = 0...100
    nonisolated static let maximumGain: Double = 12

    /// Smooth weight curves mapping (low, mid, high) sliders onto the 10 bands.
    private static let threeBandWeights: [[Float]] = [
        [1.0, 0.9, 0.6, 0.25, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
        [0.0, 0.0, 0.2, 0.6, 1.0, 1.0, 0.6, 0.2, 0.0, 0.0],
        [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.25, 0.6, 0.9, 1.0],
    ]

    private enum Keys {
        static let enabled = "equalizer.enabled"
        static let mode = "equalizer.mode"
        static let gains = "equalizer.gains"
        static let selectedPresetID = "equalizer.selectedPresetID"
        static let customPresets = "equalizer.customPresets"
        static let reverbPreset = "equalizer.reverbPreset"
        static let reverbMix = "equalizer.reverbMix"
        static let preampAuto = "equalizer.preampAuto"
        static let manualPreampGain = "equalizer.manualPreampGain"
    }

    @Published var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Keys.enabled)
            refreshOutput()
        }
    }

    @Published var mode: EqualizerMode {
        didSet {
            defaults.set(mode.rawValue, forKey: Keys.mode)
        }
    }

    @Published private(set) var gains: [Float] {
        didSet {
            schedulePersist()
            if !isBatchUpdating {
                refreshOutput()
            }
        }
    }

    @Published private(set) var selectedPresetID: String? {
        didSet {
            defaults.set(selectedPresetID, forKey: Keys.selectedPresetID)
        }
    }

    @Published private(set) var customPresets: [EqualizerPreset] {
        didSet {
            persistCustomPresets()
        }
    }

    @Published var reverbPreset: EqualizerReverbPreset {
        didSet {
            defaults.set(reverbPreset.rawValue, forKey: Keys.reverbPreset)
            if !isBatchUpdating {
                refreshOutput()
            }
        }
    }

    @Published var reverbMix: Float {
        didSet {
            let clamped = min(max(reverbMix, Self.reverbMixRange.lowerBound), Self.reverbMixRange.upperBound)
            if clamped != reverbMix {
                reverbMix = clamped
                return
            }
            schedulePersist()
            if !isBatchUpdating {
                refreshOutput()
            }
        }
    }

    @Published private(set) var isPreampAuto: Bool {
        didSet {
            defaults.set(isPreampAuto, forKey: Keys.preampAuto)
            if !isBatchUpdating {
                refreshOutput()
            }
        }
    }

    @Published private(set) var manualPreampGain: Float {
        didSet {
            let clamped = Self.clampPreamp(manualPreampGain)
            if clamped != manualPreampGain {
                manualPreampGain = clamped
                return
            }
            schedulePersist()
            if !isBatchUpdating {
                refreshOutput()
            }
        }
    }

    @Published private(set) var outputState: EqualizerOutputState = .bypassed

    private let defaults: UserDefaults
    private var pendingPersistWorkItem: DispatchWorkItem?
    private var isBatchUpdating = false

    /// User custom presets appear first, followed by built-in presets.
    var allPresets: [EqualizerPreset] {
        customPresets + EqualizerPreset.builtIn
    }

    var activePresetName: String {
        if let id = selectedPresetID, let match = allPresets.first(where: { $0.id == id }) {
            return match.name
        }
        return String(localized: "自定义")
    }

    var isFlat: Bool {
        gains.allSatisfy { abs($0) < 0.01 }
    }

    static func recommendedPreamp(for gains: [Float]) -> Float {
        let maxPositive = gains.max() ?? 0
        // Compensate half the peak positive boost so perceived loudness stays
        // close to bypass while leaving headroom against clipping.
        let raw = -(max(0, maxPositive) * 0.5)
        let snapped = (raw * 2).rounded() / 2
        return clampPreamp(snapped)
    }

    var recommendedPreampGain: Float {
        Self.recommendedPreamp(for: gains)
    }

    var effectivePreampGain: Float {
        isPreampAuto ? recommendedPreampGain : manualPreampGain
    }

    var hasAnyEffectConfigured: Bool {
        !isFlat
            || (!isPreampAuto && abs(manualPreampGain - recommendedPreampGain) >= 0.05)
            || (reverbPreset != .off && reverbMix > 0.5)
    }

    /// Representative (low, mid, high) slider values derived from the shared 10-band curve.
    var threeBandGains: [Float] {
        [
            average(of: [gains[0], gains[1], gains[2]]),
            average(of: [gains[4], gains[5]]),
            average(of: [gains[7], gains[8], gains[9]]),
        ]
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = defaults.object(forKey: Keys.enabled) as? Bool ?? false
        mode = defaults.string(forKey: Keys.mode).flatMap(EqualizerMode.init) ?? .tenBand

        let initialGains: [Float]
        if let storedGains = defaults.array(forKey: Keys.gains) as? [NSNumber],
           storedGains.count == Self.bandCount {
            initialGains = storedGains.map { Self.clampGain($0.floatValue) }
        } else {
            initialGains = Array(repeating: 0, count: Self.bandCount)
        }
        gains = initialGains

        let isInitialFlat = initialGains.allSatisfy { abs($0) < 0.05 }
        if let storedPresetID = defaults.string(forKey: Keys.selectedPresetID) {
            selectedPresetID = storedPresetID
        } else {
            selectedPresetID = isInitialFlat ? EqualizerPreset.flatID : nil
        }

        if let data = defaults.data(forKey: Keys.customPresets),
           let decoded = try? JSONDecoder().decode([EqualizerPreset].self, from: data) {
            customPresets = decoded.filter { !$0.isBuiltIn && $0.gains.count == Self.bandCount }
        } else {
            customPresets = []
        }

        reverbPreset = defaults.string(forKey: Keys.reverbPreset)
            .flatMap(EqualizerReverbPreset.init) ?? .off
        let storedMix = (defaults.object(forKey: Keys.reverbMix) as? NSNumber)?.floatValue ?? 25
        reverbMix = min(max(storedMix, Self.reverbMixRange.lowerBound), Self.reverbMixRange.upperBound)

        isPreampAuto = defaults.object(forKey: Keys.preampAuto) as? Bool ?? true
        let storedPreamp = (defaults.object(forKey: Keys.manualPreampGain) as? NSNumber)?.floatValue
            ?? Self.recommendedPreamp(for: initialGains)
        manualPreampGain = Self.clampPreamp(storedPreamp)

        refreshOutput()
    }

    func setBandGain(_ index: Int, value: Float) {
        guard gains.indices.contains(index) else { return }
        var updated = gains
        updated[index] = Self.clampGain(value)
        gains = updated
        selectedPresetID = matchingPresetID(for: updated)
    }

    func setThreeBandGain(band: Int, value: Float) {
        guard (0..<3).contains(band) else { return }
        var macro = threeBandGains
        macro[band] = Self.clampGain(value)
        var updated = Array(repeating: Float(0), count: Self.bandCount)
        for index in 0..<Self.bandCount {
            let sum = macro[0] * Self.threeBandWeights[0][index]
                + macro[1] * Self.threeBandWeights[1][index]
                + macro[2] * Self.threeBandWeights[2][index]
            updated[index] = Self.clampGain(sum)
        }
        gains = updated
        selectedPresetID = matchingPresetID(for: updated)
    }

    func setManualPreampGain(_ value: Float) {
        let snapped = (value * 2).rounded() / 2
        let clamped = Self.clampPreamp(snapped)
        isBatchUpdating = true
        isPreampAuto = false
        manualPreampGain = clamped
        isBatchUpdating = false
        refreshOutput()
    }

    func resetPreampToAuto() {
        isBatchUpdating = true
        isPreampAuto = true
        manualPreampGain = recommendedPreampGain
        isBatchUpdating = false
        persistNow()
        refreshOutput()
    }

    func applyPreset(_ preset: EqualizerPreset) {
        guard preset.gains.count == Self.bandCount else { return }
        let appliedGains = preset.gains.map(Self.clampGain)
        isBatchUpdating = true
        gains = appliedGains
        selectedPresetID = preset.id
        if let savedPreamp = preset.preampGain {
            isPreampAuto = false
            manualPreampGain = Self.clampPreamp(savedPreamp)
        } else {
            isPreampAuto = true
            manualPreampGain = Self.recommendedPreamp(for: appliedGains)
        }
        isBatchUpdating = false
        persistNow()
        refreshOutput()
    }

    func resetAll() {
        isBatchUpdating = true
        if let flat = EqualizerPreset.builtIn.first(where: { $0.id == EqualizerPreset.flatID }) {
            let appliedGains = flat.gains.map(Self.clampGain)
            gains = appliedGains
            selectedPresetID = flat.id
        } else {
            gains = Array(repeating: 0, count: Self.bandCount)
            selectedPresetID = EqualizerPreset.flatID
        }
        isPreampAuto = true
        manualPreampGain = 0
        reverbPreset = .off
        isBatchUpdating = false
        persistNow()
        refreshOutput()
    }

    @discardableResult
    func saveCustomPreset(name: String) -> EqualizerPreset? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let preset = EqualizerPreset(
            id: "custom.\(UUID().uuidString)",
            name: trimmed,
            gains: gains,
            isBuiltIn: false,
            preampGain: isPreampAuto ? nil : manualPreampGain
        )
        customPresets.insert(preset, at: 0)
        selectedPresetID = preset.id
        return preset
    }

    func renameCustomPreset(id: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = customPresets.firstIndex(where: { $0.id == id }) else { return }
        customPresets[index].name = trimmed
    }

    func deleteCustomPreset(id: String) {
        customPresets.removeAll { $0.id == id }
        if selectedPresetID == id {
            selectedPresetID = matchingPresetID(for: gains)
        }
    }

    func refreshOutput() {
        let featureOn = SettingsManager.shared.equalizerFeatureEnabled
        let next: EqualizerOutputState
        if featureOn, isEnabled {
            let preamp = effectivePreampGain
            next = EqualizerOutputState(
                isEQEnabled: !isFlat || abs(preamp) >= 0.01,
                bandGains: gains.map(Double.init),
                preampGain: Double(preamp),
                reverbPreset: reverbPreset,
                reverbMix: reverbPreset == .off ? 0 : reverbMix
            )
        } else {
            next = .bypassed
        }
        if outputState != next {
            outputState = next
        }
    }

    private func schedulePersist() {
        pendingPersistWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.persistNow() }
        pendingPersistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func persistNow() {
        pendingPersistWorkItem?.cancel()
        pendingPersistWorkItem = nil
        defaults.set(gains, forKey: Keys.gains)
        defaults.set(selectedPresetID, forKey: Keys.selectedPresetID)
        defaults.set(reverbMix, forKey: Keys.reverbMix)
        defaults.set(isPreampAuto, forKey: Keys.preampAuto)
        defaults.set(manualPreampGain, forKey: Keys.manualPreampGain)
    }

    private func matchingPresetID(for candidate: [Float]) -> String? {
        allPresets.first { preset in
            zip(preset.gains, candidate).allSatisfy { abs($0 - $1) < 0.05 }
        }?.id
    }

    private func persistCustomPresets() {
        if let data = try? JSONEncoder().encode(customPresets) {
            defaults.set(data, forKey: Keys.customPresets)
        }
    }

    private func average(of values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        return Self.clampGain(values.reduce(0, +) / Float(values.count))
    }

    private static func clampGain(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, gainRange.lowerBound), gainRange.upperBound)
    }

    private static func clampPreamp(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, preampRange.lowerBound), preampRange.upperBound)
    }

    nonisolated fileprivate static func normalizedGains(_ values: [Double]?) -> [Double] {
        let values = values ?? []
        return bandFrequencies.indices.map { normalizedGain($0 < values.count ? values[$0] : 0) }
    }

    nonisolated fileprivate static func normalizedGain(_ value: Double) -> Double {
        let clamped = min(max(value, -maximumGain), maximumGain)
        return (clamped * 2).rounded() / 2
    }

    nonisolated fileprivate static func linearGain(for gain: Double) -> Float {
        Float(pow(10, gain / 20))
    }
}

/// Real-time 10-band peaking biquad processor implementing Moumusic's exact
/// Direct Form II Transposed filter formula, plus a pure-Swift stereo Freeverb
/// spatial reverb stage so iOS 16 and earlier never need an extra
/// `AVAudioUnitReverb` node in `AVAudioEngine`'s manual rendering graph.
/// Each `AudioPlayerRenderProcessor` owns its own instance so AutoMix dual
/// decks keep isolated filter and reverb states.
final class EqualizerBiquadProcessor: @unchecked Sendable {
    private static let maximumChannels = 8
    private static let totalFilterStates = maximumChannels * EqualizerStore.bandCount

    /// Fixed-size value-type coefficient table (zero heap allocation, zero ARC
    /// traffic when copied on the real-time audio render thread).
    private struct BandCoefficients {
        var b0: EqualizerBiquad = .identity
        var b1: EqualizerBiquad = .identity
        var b2: EqualizerBiquad = .identity
        var b3: EqualizerBiquad = .identity
        var b4: EqualizerBiquad = .identity
        var b5: EqualizerBiquad = .identity
        var b6: EqualizerBiquad = .identity
        var b7: EqualizerBiquad = .identity
        var b8: EqualizerBiquad = .identity
        var b9: EqualizerBiquad = .identity
        var activeMask: UInt16 = 0

        @inline(__always)
        subscript(index: Int) -> EqualizerBiquad {
            get {
                switch index {
                case 0: b0
                case 1: b1
                case 2: b2
                case 3: b3
                case 4: b4
                case 5: b5
                case 6: b6
                case 7: b7
                case 8: b8
                case 9: b9
                default: .identity
                }
            }
            set {
                switch index {
                case 0: b0 = newValue
                case 1: b1 = newValue
                case 2: b2 = newValue
                case 3: b3 = newValue
                case 4: b4 = newValue
                case 5: b5 = newValue
                case 6: b6 = newValue
                case 7: b7 = newValue
                case 8: b8 = newValue
                case 9: b9 = newValue
                default: break
                }
            }
        }
    }

    /// Plain value-type snapshot copied under lock on the real-time render
    /// thread with zero retain/release or heap allocation.
    private struct Snapshot {
        var enabled: Bool = false
        var preampLinear: Float = 1
        var bands = BandCoefficients()
        var resetGeneration: UInt64 = 0
        var reverbEnabled: Bool = false
        var reverbParams: EqualizerReverbParameters = .off
        var reverbEngine: Unmanaged<EqualizerFreeverbEngine>?
        var reverbResetGeneration: UInt64 = 0
    }

    private let lock = UnfairLock()
    private var snapshot = Snapshot()
    private var processingFormatIsFloat32 = false
    private var sampleRate: Double = 44_100
    private var lastAppliedState: EqualizerOutputState = .bypassed
    private var cachedReverbEngine: EqualizerFreeverbEngine?
    private var cachedReverbSampleRate: Double = 0
    /// Retains any allocated reverb engines until processor `deinit` (after
    /// hardware render callbacks have stopped) so the audio thread never runs
    /// `swift_release` or `free()`.
    private var ownedReverbEngines: [EqualizerFreeverbEngine] = []
    private var lastReverbPreset: EqualizerReverbPreset = .off

    // Accessed exclusively on the real-time audio render thread.
    private var lastResetGeneration: UInt64 = 0
    private var lastActiveMask: UInt16 = 0
    private var lastReverbResetGeneration: UInt64 = 0
    private let filterStates: UnsafeMutablePointer<EqualizerBiquadState>

    init(format: AudioStreamBasicDescription) {
        let states = UnsafeMutablePointer<EqualizerBiquadState>.allocate(capacity: Self.totalFilterStates)
        states.initialize(repeating: .zero, count: Self.totalFilterStates)
        self.filterStates = states
        prepare(with: format)
    }

    deinit {
        filterStates.deallocate()
    }

    func prepare(with format: AudioStreamBasicDescription) {
        let sr = max(format.mSampleRate, 8_000)
        let isFloat32 = format.mFormatID == kAudioFormatLinearPCM
            && format.mBitsPerChannel == 32
            && (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0

        lock.lock()
        sampleRate = sr
        processingFormatIsFloat32 = isFloat32
        let currentState = lastAppliedState
        let needsReverb = currentState.reverbPreset != .off && currentState.reverbMix > 0.5
        lock.unlock()

        let bands = Self.buildBandCoefficients(from: currentState.bandGains, sampleRate: sr)
        let reverbEngine = needsReverb ? EqualizerFreeverbEngine(sampleRate: sr) : nil

        lock.lock()
        if sampleRate == sr {
            snapshot.bands = bands
            if let reverbEngine {
                ownedReverbEngines.append(reverbEngine)
                cachedReverbEngine = reverbEngine
                cachedReverbSampleRate = sr
                snapshot.reverbEngine = Unmanaged.passUnretained(reverbEngine)
            } else {
                cachedReverbEngine = nil
                cachedReverbSampleRate = 0
                snapshot.reverbEngine = nil
            }
        }
        snapshot.resetGeneration &+= 1
        snapshot.reverbResetGeneration &+= 1
        lock.unlock()
    }

    /// Schedules a click-free reset of biquad filter states and reverb delay
    /// lines on the next render callback (called on pause, stop, and seek so
    /// stale reverb tails never bleed across playback boundaries).
    func resetState() {
        lock.lock()
        snapshot.resetGeneration &+= 1
        snapshot.reverbResetGeneration &+= 1
        lock.unlock()
    }

    func apply(_ state: EqualizerOutputState) {
        lock.lock()
        let sr = sampleRate
        lastAppliedState = state
        let existingEngine = cachedReverbSampleRate == sr ? cachedReverbEngine : nil
        lock.unlock()

        // Compute biquad coefficients and allocate reverb delay lines outside
        // the lock so UI updates never stall the real-time audio render thread.
        let preampLinear = EqualizerStore.linearGain(for: EqualizerStore.normalizedGain(state.preampGain))
        let bands = Self.buildBandCoefficients(from: state.bandGains, sampleRate: sr)
        let reverbParams = EqualizerReverbParameters(preset: state.reverbPreset, mix: state.reverbMix)
        let reverbEnabled = reverbParams.isEnabled
        let allocatedReverbEngine: EqualizerFreeverbEngine?
        if reverbEnabled, existingEngine == nil {
            allocatedReverbEngine = EqualizerFreeverbEngine(sampleRate: sr)
        } else {
            allocatedReverbEngine = nil
        }

        lock.lock()
        let wasEnabled = snapshot.enabled
        let wasReverbEnabled = snapshot.reverbEnabled
        let presetChanged = lastReverbPreset != state.reverbPreset
        snapshot.enabled = state.isEQEnabled
        snapshot.preampLinear = preampLinear
        snapshot.bands = bands
        if !wasEnabled && state.isEQEnabled {
            snapshot.resetGeneration &+= 1
        }
        snapshot.reverbEnabled = reverbEnabled
        snapshot.reverbParams = reverbParams
        if sampleRate == sr {
            if let allocatedReverbEngine {
                ownedReverbEngines.append(allocatedReverbEngine)
                cachedReverbEngine = allocatedReverbEngine
                cachedReverbSampleRate = sr
                snapshot.reverbEngine = Unmanaged.passUnretained(allocatedReverbEngine)
            } else if let existingEngine {
                cachedReverbEngine = existingEngine
                cachedReverbSampleRate = sr
                snapshot.reverbEngine = Unmanaged.passUnretained(existingEngine)
            }
        }
        if reverbEnabled && (!wasReverbEnabled || presetChanged) {
            snapshot.reverbResetGeneration &+= 1
        }
        lastReverbPreset = state.reverbPreset
        lock.unlock()
    }

    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard frameCount > 0 else { return }

        lock.lock()
        let snap = snapshot
        let isFloat32 = processingFormatIsFloat32
        lock.unlock()

        guard isFloat32, snap.enabled || snap.reverbEnabled else { return }

        if snap.enabled {
            let activeMask = snap.bands.activeMask
            if lastResetGeneration != snap.resetGeneration {
                filterStates.initialize(repeating: .zero, count: Self.totalFilterStates)
                lastResetGeneration = snap.resetGeneration
                lastActiveMask = activeMask
            } else {
                let newlyActivated = activeMask & ~lastActiveMask
                if newlyActivated != 0 {
                    let bandCount = EqualizerStore.bandCount
                    for band in 0..<bandCount where (newlyActivated & (1 << band)) != 0 {
                        for channel in 0..<Self.maximumChannels {
                            filterStates[channel * bandCount + band] = .zero
                        }
                    }
                }
                lastActiveMask = activeMask
            }

            let preampLinear = snap.preampLinear
            let hasPreamp = abs(preampLinear - 1) >= 0.0001
            if activeMask != 0 || hasPreamp {
                let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
                let bandCount = EqualizerStore.bandCount
                var firstChannelIndex = 0
                for buffer in buffers {
                    let channelCount = max(Int(buffer.mNumberChannels), 1)
                    defer { firstChannelIndex += channelCount }
                    guard let rawData = buffer.mData else { continue }
                    let samples = rawData.assumingMemoryBound(to: Float.self)
                    let availableFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channelCount)
                    let framesToProcess = min(frameCount, availableFrames)
                    guard framesToProcess > 0 else { continue }

                    if activeMask == 0 {
                        let totalSamples = framesToProcess * channelCount
                        for idx in 0..<totalSamples {
                            let raw = samples[idx]
                            let scaled = raw.isFinite ? raw * preampLinear : 0
                            samples[idx] = min(max(scaled, -4), 4)
                        }
                        continue
                    }

                    for channelOffset in 0..<channelCount {
                        let channel = min(firstChannelIndex + channelOffset, Self.maximumChannels - 1)
                        let stateOffset = channel * bandCount
                        for frame in 0..<framesToProcess {
                            let sampleIndex = frame * channelCount + channelOffset
                            let raw = samples[sampleIndex]
                            var sample = raw.isFinite ? raw * preampLinear : 0
                            var mask = activeMask
                            while mask != 0 {
                                let band = mask.trailingZeroBitCount
                                mask &= mask - 1
                                let stateIndex = stateOffset + band
                                let coefficient = snap.bands[band]
                                var state = filterStates[stateIndex]
                                var filtered = coefficient.b0 * sample + state.z1
                                var z1 = coefficient.b1 * sample - coefficient.a1 * filtered + state.z2
                                var z2 = coefficient.b2 * sample - coefficient.a2 * filtered
                                if !filtered.isFinite || !z1.isFinite || !z2.isFinite {
                                    filtered = 0
                                    z1 = 0
                                    z2 = 0
                                } else {
                                    if abs(z1) < 1e-20 { z1 = 0 }
                                    if abs(z2) < 1e-20 { z2 = 0 }
                                }
                                state.z1 = z1
                                state.z2 = z2
                                filterStates[stateIndex] = state
                                sample = filtered
                            }
                            samples[sampleIndex] = sample.isFinite ? min(max(sample, -4), 4) : 0
                        }
                    }
                }
            }
        }

        if snap.reverbEnabled, let reverbRef = snap.reverbEngine {
            let reverbEngine = reverbRef.takeUnretainedValue()
            if lastReverbResetGeneration != snap.reverbResetGeneration {
                reverbEngine.clear()
                lastReverbResetGeneration = snap.reverbResetGeneration
            }
            reverbEngine.process(bufferList: bufferList, frameCount: frameCount, params: snap.reverbParams)
        }
    }

    private static func buildBandCoefficients(
        from gains: [Double],
        sampleRate: Double
    ) -> BandCoefficients {
        let normalized = EqualizerStore.normalizedGains(gains)
        var result = BandCoefficients()
        for index in 0..<EqualizerStore.bandCount {
            let gain = normalized[index]
            guard abs(gain) > 0.001 else { continue }
            result[index] = EqualizerBiquad.peaking(
                frequency: EqualizerStore.bandFrequencies[index],
                gain: gain,
                sampleRate: sampleRate
            )
            result.activeMask |= (1 << index)
        }
        return result
    }
}

private struct EqualizerBiquad {
    let b0: Float
    let b1: Float
    let b2: Float
    let a1: Float
    let a2: Float

    static let identity = EqualizerBiquad(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    static func peaking(frequency: Double, gain: Double, sampleRate: Double) -> EqualizerBiquad {
        guard abs(gain) > 0.001 else { return .identity }
        let f = min(max(frequency, 20), sampleRate * 0.45)
        let amplitude = pow(10, gain / 40)
        let omega = 2 * Double.pi * f / sampleRate
        let alpha = sin(omega) / 2
        let cosine = cos(omega)
        let a0 = 1 + alpha / amplitude
        return EqualizerBiquad(
            b0: Float((1 + alpha * amplitude) / a0),
            b1: Float((-2 * cosine) / a0),
            b2: Float((1 - alpha * amplitude) / a0),
            a1: Float((-2 * cosine) / a0),
            a2: Float((1 - alpha / amplitude) / a0)
        )
    }
}

private struct EqualizerBiquadState {
    var z1: Float = 0
    var z2: Float = 0
    static let zero = EqualizerBiquadState()
}

private struct EqualizerReverbParameters {
    let isEnabled: Bool
    let feedback: Float
    let damp1: Float
    let damp2: Float
    let wet1: Float
    let wet2: Float
    let dry: Float

    static let off = EqualizerReverbParameters(
        isEnabled: false,
        feedback: 0,
        damp1: 0,
        damp2: 1,
        wet1: 0,
        wet2: 0,
        dry: 1
    )

    init(
        isEnabled: Bool,
        feedback: Float,
        damp1: Float,
        damp2: Float,
        wet1: Float,
        wet2: Float,
        dry: Float
    ) {
        self.isEnabled = isEnabled
        self.feedback = feedback
        self.damp1 = damp1
        self.damp2 = damp2
        self.wet1 = wet1
        self.wet2 = wet2
        self.dry = dry
    }

    init(preset: EqualizerReverbPreset, mix: Float) {
        guard preset != .off, mix > 0.5 else {
            self = .off
            return
        }
        let m = min(max(mix / 100, 0), 1)
        let roomSize: Float
        let damping: Float
        let width: Float
        let wetScale: Float
        switch preset {
        case .off:
            self = .off
            return
        case .smallRoom:
            roomSize = 0.72; damping = 0.55; width = 0.70; wetScale = 1.35
        case .mediumHall:
            roomSize = 0.82; damping = 0.42; width = 0.85; wetScale = 1.60
        case .largeHall:
            roomSize = 0.88; damping = 0.35; width = 0.92; wetScale = 1.80
        case .cathedral:
            roomSize = 0.93; damping = 0.25; width = 1.00; wetScale = 2.00
        case .plate:
            roomSize = 0.84; damping = 0.18; width = 0.80; wetScale = 1.75
        case .wideSpace:
            roomSize = 0.90; damping = 0.30; width = 1.00; wetScale = 1.95
        }
        let wet = m * wetScale
        self.isEnabled = true
        self.feedback = roomSize
        self.damp1 = damping
        self.damp2 = 1 - damping
        self.wet1 = wet * (width * 0.5 + 0.5)
        self.wet2 = wet * ((1 - width) * 0.5)
        self.dry = 1 - m * 0.35
    }
}

/// Flat-buffer stereo Freeverb (8 parallel damped comb filters + 4 series
/// allpass filters per channel). Constructed off the render thread and mutated
/// exclusively on the real-time audio render thread with zero allocations,
/// zero Swift bounds checks, and zero ARC traffic.
private final class EqualizerFreeverbEngine: @unchecked Sendable {
    private static let baseCombLengths = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    private static let baseAllpassLengths = [556, 441, 341, 225]
    private static let combCount = 8
    private static let allpassCount = 4
    private static let totalCombs = combCount * 2
    private static let totalAllpasses = allpassCount * 2
    private static let stereoSpread = 23
    private static let inputGain: Float = 0.015
    private static let allpassFeedback: Float = 0.5

    private let delayStorage: UnsafeMutablePointer<Float>
    private let totalSamples: Int
    private let combBase: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let combLength: UnsafeMutablePointer<Int>
    private let combIndex: UnsafeMutablePointer<Int>
    private let combStore: UnsafeMutablePointer<Float>
    private let allpassBase: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let allpassLength: UnsafeMutablePointer<Int>
    private let allpassIndex: UnsafeMutablePointer<Int>

    init(sampleRate: Double) {
        let scale = max(sampleRate, 8_000) / 44_100.0
        let spread = max(Int((Double(Self.stereoSpread) * scale).rounded()), 1)

        var combLengths = Array(repeating: 0, count: Self.totalCombs)
        var allpassLengths = Array(repeating: 0, count: Self.totalAllpasses)
        var sum = 0
        for i in 0..<Self.combCount {
            let leftLen = max(Int((Double(Self.baseCombLengths[i]) * scale).rounded()), 8)
            let rightLen = max(leftLen + spread, 8)
            combLengths[i] = leftLen
            combLengths[i + Self.combCount] = rightLen
            sum += leftLen + rightLen
        }
        for i in 0..<Self.allpassCount {
            let leftLen = max(Int((Double(Self.baseAllpassLengths[i]) * scale).rounded()), 8)
            let rightLen = max(leftLen + spread, 8)
            allpassLengths[i] = leftLen
            allpassLengths[i + Self.allpassCount] = rightLen
            sum += leftLen + rightLen
        }

        totalSamples = sum
        delayStorage = UnsafeMutablePointer<Float>.allocate(capacity: sum)
        delayStorage.initialize(repeating: 0, count: sum)

        combBase = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: Self.totalCombs)
        combLength = UnsafeMutablePointer<Int>.allocate(capacity: Self.totalCombs)
        combIndex = UnsafeMutablePointer<Int>.allocate(capacity: Self.totalCombs)
        combStore = UnsafeMutablePointer<Float>.allocate(capacity: Self.totalCombs)

        allpassBase = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: Self.totalAllpasses)
        allpassLength = UnsafeMutablePointer<Int>.allocate(capacity: Self.totalAllpasses)
        allpassIndex = UnsafeMutablePointer<Int>.allocate(capacity: Self.totalAllpasses)

        var offset = 0
        for i in 0..<Self.totalCombs {
            combBase[i] = delayStorage.advanced(by: offset)
            combLength[i] = combLengths[i]
            combIndex[i] = 0
            combStore[i] = 0
            offset += combLengths[i]
        }
        for i in 0..<Self.totalAllpasses {
            allpassBase[i] = delayStorage.advanced(by: offset)
            allpassLength[i] = allpassLengths[i]
            allpassIndex[i] = 0
            offset += allpassLengths[i]
        }
    }

    deinit {
        delayStorage.deallocate()
        combBase.deallocate()
        combLength.deallocate()
        combIndex.deallocate()
        combStore.deallocate()
        allpassBase.deallocate()
        allpassLength.deallocate()
        allpassIndex.deallocate()
    }

    func clear() {
        delayStorage.initialize(repeating: 0, count: totalSamples)
        combIndex.initialize(repeating: 0, count: Self.totalCombs)
        combStore.initialize(repeating: 0, count: Self.totalCombs)
        allpassIndex.initialize(repeating: 0, count: Self.totalAllpasses)
    }

    func process(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int,
        params: EqualizerReverbParameters
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !buffers.isEmpty else { return }

        if buffers.count == 1 {
            let buffer = buffers[0]
            let channels = max(Int(buffer.mNumberChannels), 1)
            guard let rawData = buffer.mData else { return }
            let samples = rawData.assumingMemoryBound(to: Float.self)
            let availableFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            let frames = min(frameCount, availableFrames)
            guard frames > 0 else { return }

            if channels >= 2 {
                for frame in 0..<frames {
                    let base = frame * channels
                    let inL = samples[base]
                    let inR = samples[base + 1]
                    let (outL, outR) = processStereoSample(inL: inL, inR: inR, params: params)
                    samples[base] = outL
                    samples[base + 1] = outR
                }
            } else {
                for frame in 0..<frames {
                    let input = samples[frame]
                    let (outL, outR) = processStereoSample(inL: input, inR: input, params: params)
                    samples[frame] = (outL + outR) * 0.5
                }
            }
        } else if buffers.count >= 2,
                  let rawL = buffers[0].mData,
                  let rawR = buffers[1].mData {
            let samplesL = rawL.assumingMemoryBound(to: Float.self)
            let samplesR = rawR.assumingMemoryBound(to: Float.self)
            let framesL = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let framesR = Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size
            let frames = min(frameCount, framesL, framesR)
            guard frames > 0 else { return }
            for frame in 0..<frames {
                let (outL, outR) = processStereoSample(inL: samplesL[frame], inR: samplesR[frame], params: params)
                samplesL[frame] = outL
                samplesR[frame] = outR
            }
        }
    }

    @inline(__always)
    private func processStereoSample(
        inL: Float,
        inR: Float,
        params: EqualizerReverbParameters
    ) -> (Float, Float) {
        let safeInL: Float = inL.isFinite ? inL : 0
        let safeInR: Float = inR.isFinite ? inR : 0
        let monoInput = (safeInL + safeInR) * Self.inputGain
        var accL: Float = 0
        var accR: Float = 0
        let fb = params.feedback
        let d1 = params.damp1
        let d2 = params.damp2

        for i in 0..<Self.combCount {
            let bufL = combBase[i]
            let idxL = combIndex[i]
            let outL = bufL[idxL]
            var storeL = outL * d2 + combStore[i] * d1
            if !storeL.isFinite || abs(storeL) < 1e-20 { storeL = 0 }
            combStore[i] = storeL
            var nextL = monoInput + storeL * fb
            if !nextL.isFinite { nextL = 0 }
            bufL[idxL] = nextL
            let nextIdxL = idxL + 1
            combIndex[i] = nextIdxL >= combLength[i] ? 0 : nextIdxL
            accL += outL

            let r = i + Self.combCount
            let bufR = combBase[r]
            let idxR = combIndex[r]
            let outR = bufR[idxR]
            var storeR = outR * d2 + combStore[r] * d1
            if !storeR.isFinite || abs(storeR) < 1e-20 { storeR = 0 }
            combStore[r] = storeR
            var nextR = monoInput + storeR * fb
            if !nextR.isFinite { nextR = 0 }
            bufR[idxR] = nextR
            let nextIdxR = idxR + 1
            combIndex[r] = nextIdxR >= combLength[r] ? 0 : nextIdxR
            accR += outR
        }

        for i in 0..<Self.allpassCount {
            let bufL = allpassBase[i]
            let idxL = allpassIndex[i]
            let bufOutL = bufL[idxL]
            var nextL = accL + bufOutL * Self.allpassFeedback
            if !nextL.isFinite || abs(nextL) < 1e-20 { nextL = 0 }
            bufL[idxL] = nextL
            let nextIdxL = idxL + 1
            allpassIndex[i] = nextIdxL >= allpassLength[i] ? 0 : nextIdxL
            accL = bufOutL - accL

            let r = i + Self.allpassCount
            let bufR = allpassBase[r]
            let idxR = allpassIndex[r]
            let bufOutR = bufR[idxR]
            var nextR = accR + bufOutR * Self.allpassFeedback
            if !nextR.isFinite || abs(nextR) < 1e-20 { nextR = 0 }
            bufR[idxR] = nextR
            let nextIdxR = idxR + 1
            allpassIndex[r] = nextIdxR >= allpassLength[r] ? 0 : nextIdxR
            accR = bufOutR - accR
        }

        let outL = safeInL * params.dry + accL * params.wet1 + accR * params.wet2
        let outR = safeInR * params.dry + accR * params.wet1 + accL * params.wet2
        let clampedL = outL.isFinite ? min(max(outL, -4), 4) : safeInL
        let clampedR = outR.isFinite ? min(max(outR, -4), 4) : safeInR
        return (clampedL, clampedR)
    }
}

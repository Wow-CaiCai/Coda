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

    var factoryPreset: AVAudioUnitReverbPreset? {
        switch self {
        case .off: nil
        case .smallRoom: .smallRoom
        case .mediumHall: .mediumHall
        case .largeHall: .largeHall
        case .cathedral: .cathedral
        case .plate: .plate
        case .wideSpace: .largeChamber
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

        selectedPresetID = defaults.string(forKey: Keys.selectedPresetID) ?? EqualizerPreset.flatID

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
                reverbMix: reverbMix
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
/// Direct Form II Transposed filter formula. Each `AudioPlayerRenderProcessor`
/// owns its own instance so AutoMix dual decks keep isolated filter states.
final class EqualizerBiquadProcessor: @unchecked Sendable {
    private static let maximumChannels = 8

    private struct Snapshot {
        var enabled: Bool = false
        var preampLinear: Float = 1
        var activeBands: [(bandIndex: Int, coeff: EqualizerBiquad)] = []
        var resetGeneration: UInt64 = 0
    }

    private let lock = UnfairLock()
    private var snapshot = Snapshot()
    private var processingFormatIsFloat32 = false
    private var sampleRate: Double = 44_100
    private var lastAppliedState: EqualizerOutputState = .bypassed

    // Accessed exclusively on the real-time audio render thread.
    private var lastResetGeneration: UInt64 = 0
    private var filterStates: [EqualizerBiquadState] = Array(
        repeating: .zero,
        count: maximumChannels * EqualizerStore.bandCount
    )

    init(format: AudioStreamBasicDescription) {
        prepare(with: format)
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
        lock.unlock()

        let activeBands = Self.buildActiveBands(from: currentState.bandGains, sampleRate: sr)

        lock.lock()
        if sampleRate == sr {
            snapshot.activeBands = activeBands
        }
        snapshot.resetGeneration &+= 1
        lock.unlock()
    }

    func apply(_ state: EqualizerOutputState) {
        lock.lock()
        let sr = sampleRate
        lastAppliedState = state
        lock.unlock()

        // Compute biquad coefficients outside the lock so slider drags never
        // stall the real-time audio render thread.
        let preampLinear = EqualizerStore.linearGain(for: EqualizerStore.normalizedGain(state.preampGain))
        let activeBands = Self.buildActiveBands(from: state.bandGains, sampleRate: sr)

        lock.lock()
        let wasEnabled = snapshot.enabled
        snapshot.enabled = state.isEQEnabled
        snapshot.preampLinear = preampLinear
        snapshot.activeBands = activeBands
        if !wasEnabled && state.isEQEnabled {
            snapshot.resetGeneration &+= 1
        }
        lock.unlock()
    }

    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard frameCount > 0 else { return }

        lock.lock()
        let snap = snapshot
        let isFloat32 = processingFormatIsFloat32
        lock.unlock()

        guard snap.enabled, isFloat32 else { return }

        if lastResetGeneration != snap.resetGeneration {
            for index in filterStates.indices {
                filterStates[index] = .zero
            }
            lastResetGeneration = snap.resetGeneration
        }

        let activeBands = snap.activeBands
        let preampLinear = snap.preampLinear
        if activeBands.isEmpty && abs(preampLinear - 1) < 0.0001 {
            return
        }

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

            for channelOffset in 0..<channelCount {
                let channel = min(firstChannelIndex + channelOffset, Self.maximumChannels - 1)
                let stateOffset = channel * bandCount
                for frame in 0..<framesToProcess {
                    let sampleIndex = frame * channelCount + channelOffset
                    var sample = samples[sampleIndex] * preampLinear
                    for active in activeBands {
                        let stateIndex = stateOffset + active.bandIndex
                        let coefficient = active.coeff
                        var state = filterStates[stateIndex]
                        let filtered = coefficient.b0 * sample + state.z1
                        state.z1 = coefficient.b1 * sample - coefficient.a1 * filtered + state.z2
                        state.z2 = coefficient.b2 * sample - coefficient.a2 * filtered
                        filterStates[stateIndex] = state
                        sample = filtered
                    }
                    samples[sampleIndex] = sample.isFinite ? min(max(sample, -4), 4) : 0
                }
            }
        }
    }

    private static func buildActiveBands(
        from gains: [Double],
        sampleRate: Double
    ) -> [(bandIndex: Int, coeff: EqualizerBiquad)] {
        let normalized = EqualizerStore.normalizedGains(gains)
        var result: [(bandIndex: Int, coeff: EqualizerBiquad)] = []
        result.reserveCapacity(EqualizerStore.bandCount)
        for index in 0..<EqualizerStore.bandCount {
            let gain = normalized[index]
            guard abs(gain) > 0.001 else { continue }
            let coeff = EqualizerBiquad.peaking(
                frequency: EqualizerStore.bandFrequencies[index],
                gain: gain,
                sampleRate: sampleRate
            )
            result.append((bandIndex: index, coeff: coeff))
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

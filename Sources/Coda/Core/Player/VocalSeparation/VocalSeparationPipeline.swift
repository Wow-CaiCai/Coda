import Accelerate
@preconcurrency import AVFoundation
import CoreML
import CVocalRingBuffer
import Foundation

/// Real-time + whole-track-precomputing vocal separation pipeline running on the
/// Apple Neural Engine (`.cpuAndNeuralEngine`, strictly NO GPU for background safety).
/// Feeds a C11 lock-free `VocalRingBuffer` read directly by `AudioPlayerRenderProcessor`.
final class VocalSeparationPipeline: @unchecked Sendable {
    enum PipelineError: LocalizedError {
        case failedToCreateRingBuffer
        case failedToOpenAudioFile
        case failedToCreateConverter
        case failedToLoadModel(String)
        case failedToCreateMultiArray

        var errorDescription: String? {
            switch self {
            case .failedToCreateRingBuffer: return "无法分配音频环形缓冲区"
            case .failedToOpenAudioFile: return "无法读取本地音频文件"
            case .failedToCreateConverter: return "无法创建音频重采样器"
            case .failedToLoadModel(let msg): return "无法加载 CoreML 模型：\(msg)"
            case .failedToCreateMultiArray: return "无法分配模型输入张量"
            }
        }
    }

    /// Raw opaque pointer to the C11 `VocalRingBuffer`, passed into `AudioPlayerRenderProcessor`.
    var rawRingBufferPointer: OpaquePointer {
        ringBuffer
    }

    /// URL of the active track's temporary instrumental stem cache file, if open.
    var activeStemCacheURL: URL? {
        stemCache?.fileURL
    }

    /// True once the entire track's instrumental stem is cached on disk and CoreML is no longer needed.
    var isUsingCompletedCache: Bool {
        stemCache?.isCompleted == true
    }

    let outputSampleRate: Double
    let spec: VocalModelSpec
    let sourceURL: URL

    /// Serializes `MLModel.prediction(from:)` across real-time inference, background precompute,
    /// and overlapping track-change teardown so CoreML never allocates duplicate ANE/Espresso workspaces.
    /// Uses an explicit realtime-waiter count so `.background` precompute yields immediately when
    /// `.userInitiated` real-time inference needs the ANE, mitigating cross-QoS priority inversion.
    private static let predictionCondition = NSCondition()
    private static var predictionInFlight = false
    private static var waitingRealtimePredictions = 0

    /// Single set of STFT + CoreML input/output scratch buffers shared between
    /// real-time streaming and background precomputation (strictly serialized by
    /// `predictionCondition`), cutting peak vocal-separation buffer memory in half
    /// and releasing immediately once whole-track caching completes.
    private final class InferenceWorkspace {
        let stft: VocalSTFTProcessor
        let inputArray: MLMultiArray
        var outputScratch: [Float] = []

        init(spec: VocalModelSpec) throws {
            self.stft = try VocalSTFTProcessor(
                nFFT: spec.nFFT,
                hopLength: spec.hopLength,
                dimF: spec.dimF,
                dimT: spec.dimT
            )
            guard let array = try? MLMultiArray(
                shape: [1, 4, NSNumber(value: spec.dimF), NSNumber(value: spec.dimT)],
                dataType: .float32
            ) else {
                throw PipelineError.failedToCreateMultiArray
            }
            self.inputArray = array
        }
    }

    private let ringBuffer: OpaquePointer
    private var model: MLModel?
    private var inferenceWorkspace: InferenceWorkspace?
    private let stemCache: VocalStemCache?

    /// Shared serial queues reused across all tracks so CoreML/BNNS/Espresso never
    /// duplicates per-thread workspaces across GCD worker threads on track changes,
    /// and a dying track's inference buffers always deallocate before the next starts.
    private static let sharedInferenceQueue = DispatchQueue(
        label: "coda.vocal.inference",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    private static let sharedPrecomputeQueue = DispatchQueue(
        label: "coda.vocal.precompute",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )

    private struct CalibrationState {
        var delayOffsetFrames: Int64 = 0
        var hasCalibratedDelay = false
        var calibrationSearchLag: Int = 8192
    }

    private let stateLock = NSCondition()
    private var isStopped = false
    private var isBackgrounded = false
    private var currentTaskToken: UInt64 = 0
    private var calibration = CalibrationState()
    private var precomputeScheduled = false
    private var realtimeReachedEOF = false
    private var realtimeStartModelFrame: Int64 = 0
    private var actualEOFFrame: Int64?

    /// Called on an arbitrary queue when the pipeline transitions into active playback or fails.
    var onStatusChange: ((Bool, String?) -> Void)?
    /// Called on an arbitrary queue once the full-track stem cache completes and
    /// the pipeline drops its `MLModel` reference.
    var onModelReleased: (() -> Void)?

    init(
        sourceURL: URL,
        model: MLModel?,
        spec: VocalModelSpec,
        outputSampleRate: Double,
        initialVocalGain: Float
    ) throws {
        // Inspect duration once to initialize the optional whole-track stem cache at model sample rate (44.1kHz)
        // before allocating ring buffer or STFT resources. Separate `AVAudioFile` handles are opened later by
        // the streaming and precompute loops because they read independently on different queues.
        let approxFrames44k: Int64 = {
            guard let file = try? AVAudioFile(forReading: sourceURL),
                  file.processingFormat.sampleRate > 0 else { return 0 }
            let duration = Double(file.length) / file.processingFormat.sampleRate
            return Int64((duration * spec.sampleRate).rounded())
        }()
        let localCache: VocalStemCache? = approxFrames44k > 0
            ? VocalStemCache(
                sourceURL: sourceURL,
                modelVersion: spec.version,
                sampleRate: spec.sampleRate,
                totalFrames: approxFrames44k
            )
            : nil

        let resolvedModel: MLModel?
        if localCache?.isCompleted == true {
            // Whole-track cache hit: no CoreML inference needed for this track.
            resolvedModel = nil
        } else if let model {
            resolvedModel = model
        } else {
            localCache?.close()
            throw PipelineError.failedToLoadModel("未加载模型")
        }

        let resolvedOutputRate = outputSampleRate > 0 ? outputSampleRate : spec.sampleRate
        let capacityFrames = UInt32(max(resolvedOutputRate * 8.0, 44_100 * 8))
        guard let rb = vocal_ring_buffer_create(capacityFrames, resolvedOutputRate) else {
            localCache?.close()
            throw PipelineError.failedToCreateRingBuffer
        }

        let createdWorkspace: InferenceWorkspace?
        if resolvedModel != nil {
            do {
                createdWorkspace = try InferenceWorkspace(spec: spec)
            } catch {
                localCache?.close()
                vocal_ring_buffer_destroy(rb)
                throw error
            }
        } else {
            createdWorkspace = nil
        }

        vocal_ring_buffer_set_target_vocal_gain(rb, initialVocalGain)
        vocal_ring_buffer_set_underrun_recovery_frames(rb, UInt32(resolvedOutputRate * 2.0))

        self.sourceURL = sourceURL
        self.model = resolvedModel
        self.spec = spec
        self.outputSampleRate = resolvedOutputRate
        self.stemCache = localCache
        self.ringBuffer = rb
        self.inferenceWorkspace = createdWorkspace
    }

    deinit {
        stop()
        stemCache?.close()
        vocal_ring_buffer_destroy(ringBuffer)
    }

    func setTargetVocalGain(_ gain: Float) {
        vocal_ring_buffer_set_target_vocal_gain(ringBuffer, gain)
    }

    /// Pauses eager whole-track precomputation while the app is backgrounded on iOS
    /// so background Sing playback stays strictly at 1x real-time pace (~5% CPU) and
    /// never triggers iOS's 80%/60s background CPU fatal watchdog.
    func setBackgrounded(_ backgrounded: Bool) {
        var shouldSchedulePrecompute = false
        stateLock.lock()
        let changed = isBackgrounded != backgrounded
        isBackgrounded = backgrounded
        if changed {
            stateLock.broadcast()
            if !backgrounded && !isStopped && !precomputeScheduled {
                shouldSchedulePrecompute = true
            }
        }
        stateLock.unlock()
        if shouldSchedulePrecompute {
            scheduleWholeTrackPrecomputeIfNeeded()
        }
    }

    /// Temporarily pauses separation while `AudioPlayer` is mid-seek so stale pre-seek
    /// render callbacks cannot consume newly buffered target frames, while suppressing
    /// original-vocal bypass leak until post-seek separated audio is ready.
    func beginSeekPause() {
        stateLock.lock()
        currentTaskToken &+= 1
        realtimeReachedEOF = false
        stateLock.broadcast()
        stateLock.unlock()
        Self.predictionCondition.lock()
        Self.predictionCondition.broadcast()
        Self.predictionCondition.unlock()
        vocal_ring_buffer_set_seek_mute(ringBuffer, true)
        _ = vocal_ring_buffer_reset(ringBuffer, true)
    }

    /// Starts or resumes mid-song cold start from `currentStreamFrame` (in AudioPlayer's output sample rate).
    /// On cold start, keeps Bypass playing seamlessly while pre-inferring the first chunk ~0.5s ahead,
    /// then arms a 50ms crossfade at the target frame. On post-seek (`recalibrateDelay`), keeps seek-mute
    /// active with a tight lead so original vocals never leak before separated frames arrive.
    func start(fromStreamFrame currentStreamFrame: Int64, isColdStart: Bool, recalibrateDelay: Bool = false) {
        stateLock.lock()
        isStopped = false
        currentTaskToken &+= 1
        realtimeReachedEOF = false
        let token = currentTaskToken
        if recalibrateDelay {
            calibration.hasCalibratedDelay = false
            calibration.calibrationSearchLag = 22_050 // ±0.5s window to snap VBR MP3/AAC seeks to 0-sample alignment
        } else if isColdStart {
            calibration.calibrationSearchLag = 8192
        }
        let needsCalibrationSnapshot = isColdStart || recalibrateDelay || !calibration.hasCalibratedDelay
        stateLock.broadcast()
        stateLock.unlock()

        Self.predictionCondition.lock()
        Self.predictionCondition.broadcast()
        Self.predictionCondition.unlock()

        if !recalibrateDelay {
            vocal_ring_buffer_set_seek_mute(ringBuffer, false)
        }
        let generation = vocal_ring_buffer_reset(ringBuffer, !isColdStart)
        let leadSeconds: Double
        if recalibrateDelay {
            leadSeconds = (stemCache?.isCompleted == true) ? 0.12 : 0.25
        } else if isColdStart {
            leadSeconds = 0.50
        } else {
            leadSeconds = 0.0
        }
        let leadFrames = Int64((outputSampleRate * leadSeconds).rounded())
        let targetStreamFrame = max(0, currentStreamFrame + leadFrames)

        if needsCalibrationSnapshot {
            vocal_ring_buffer_request_bypass_snapshot(ringBuffer, 2048)
        }

        vocal_ring_buffer_arm(ringBuffer, (isColdStart || recalibrateDelay) ? targetStreamFrame : -1)

        Self.sharedInferenceQueue.async { [weak self] in
            #if DEBUG
            pthread_setname_np("coda.vocal.infer")
            defer { pthread_setname_np("") }
            #endif
            autoreleasepool {
                self?.runStreamingLoop(
                    startOutputFrame: targetStreamFrame,
                    generation: generation,
                    token: token
                )
            }
        }
    }

    /// Handles settled post-seek frame: restarts cleanly from the actual post-seek position
    /// with fresh encoder/VBR delay calibration.
    func handleSeekCompleted(atStreamFrame settledStreamFrame: Int64) {
        start(fromStreamFrame: max(0, settledStreamFrame), isColdStart: false, recalibrateDelay: true)
    }

    /// Smoothly disables mixing and stops background inference/precompute loops.
    func stop() {
        stateLock.lock()
        isStopped = true
        currentTaskToken &+= 1
        realtimeReachedEOF = false
        model = nil
        inferenceWorkspace = nil
        onStatusChange = nil
        onModelReleased = nil
        stateLock.broadcast()
        stateLock.unlock()

        Self.predictionCondition.lock()
        Self.predictionCondition.broadcast()
        Self.predictionCondition.unlock()

        vocal_ring_buffer_set_seek_mute(ringBuffer, false)
        vocal_ring_buffer_set_enabled(ringBuffer, false)
        _ = vocal_ring_buffer_reset(ringBuffer, false)
    }

    private func calibrationSnapshot() -> CalibrationState {
        stateLock.lock()
        let snap = calibration
        stateLock.unlock()
        return snap
    }

    private func currentDelayOffsetFrames() -> Int64 {
        stateLock.lock()
        let offset = calibration.delayOffsetFrames
        stateLock.unlock()
        return offset
    }

    private func waitOnStateCondition(forTimeInterval interval: TimeInterval, while shouldWait: () -> Bool) {
        stateLock.lock()
        if shouldWait() {
            _ = stateLock.wait(until: Date(timeIntervalSinceNow: interval))
        }
        stateLock.unlock()
    }

    private func isTokenValid(_ token: UInt64, generation: UInt64) -> Bool {
        stateLock.lock()
        let valid = !isStopped && currentTaskToken == token
        stateLock.unlock()
        return valid && vocal_ring_buffer_generation(ringBuffer) == generation
    }

    private func isRealtimeEOF() -> Bool {
        stateLock.lock()
        let eof = realtimeReachedEOF
        stateLock.unlock()
        return eof
    }

    private func isPrecomputePermittedLocked() -> Bool {
        guard !isStopped, !isBackgrounded else { return false }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return false }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return false }
        return true
    }

    private func isPrecomputePermitted() -> Bool {
        stateLock.lock()
        let permitted = isPrecomputePermittedLocked()
        stateLock.unlock()
        return permitted
    }

    private func precomputeYieldInterval() -> TimeInterval {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return 0.15
        case .fair: return 0.35
        default: return 0.60
        }
    }

    private func recordRealtimeStartModelFrame(_ frame: Int64) {
        stateLock.lock()
        realtimeStartModelFrame = max(0, frame)
        stateLock.broadcast()
        stateLock.unlock()
    }

    private func recordActualEOFFrame(_ frame: Int64) {
        let clamped = max(0, frame)
        stateLock.lock()
        if let existing = actualEOFFrame {
            actualEOFFrame = min(existing, clamped)
        } else {
            actualEOFFrame = clamped
        }
        stateLock.broadcast()
        stateLock.unlock()
    }

    private func precomputeUpperBound(total: Int64) -> Int64 {
        stateLock.lock()
        let eof = realtimeReachedEOF
        let knownEOF = actualEOFFrame
        let startFrame = realtimeStartModelFrame
        stateLock.unlock()
        let clampedTotal = knownEOF.map { min(total, $0) } ?? total
        return eof ? clampedTotal : min(clampedTotal, startFrame)
    }

    private func effectiveEOFFrame(total: Int64) -> Int64 {
        stateLock.lock()
        let knownEOF = actualEOFFrame
        stateLock.unlock()
        return knownEOF.map { min(total, $0) } ?? total
    }

    /// Calls `onStatusChange` with a lock-protected snapshot so concurrent `stop()`
    /// teardown cannot race with streaming status callbacks.
    private func notifyStatus(_ active: Bool, error: String? = nil) {
        stateLock.lock()
        let callback = isStopped ? nil : onStatusChange
        stateLock.unlock()
        callback?(active, error)
    }

    private func currentModel() -> MLModel? {
        stateLock.lock()
        let m = model
        stateLock.unlock()
        return m
    }

    private func currentInferenceWorkspace() -> InferenceWorkspace? {
        stateLock.lock()
        let ws = inferenceWorkspace
        stateLock.unlock()
        return ws
    }

    /// Drops the pipeline's strong references to `MLModel` and its shared
    /// STFT/tensor workspace once the full-track stem cache is complete.
    private func releaseModelReference() {
        stateLock.lock()
        let hadModel = model != nil
        model = nil
        inferenceWorkspace = nil
        let callback = hadModel ? onModelReleased : nil
        stateLock.unlock()
        callback?()
    }

    /// Adaptive wait until the ring buffer has at least `minWriteFrames` of free space.
    /// Uses longer intervals when paused (no playback consumption) to minimize timer wakeups.
    private func waitForRingBufferSpace(minWriteFrames: UInt32, token: UInt64, generation: UInt64) -> Bool {
        var lastConsumed = vocal_ring_buffer_consumed_frame_index(ringBuffer)
        var idlePolls = 0
        while isTokenValid(token, generation: generation) &&
              vocal_ring_buffer_available_write(ringBuffer) < minWriteFrames {
            let consumed = vocal_ring_buffer_consumed_frame_index(ringBuffer)
            let interval: TimeInterval
            if consumed == lastConsumed {
                idlePolls += 1
                interval = idlePolls >= 6 ? 0.50 : (idlePolls >= 3 ? 0.25 : 0.10)
            } else {
                lastConsumed = consumed
                idlePolls = 0
                interval = 0.08
            }
            waitOnStateCondition(forTimeInterval: interval) {
                !self.isStopped
                    && self.currentTaskToken == token
                    && vocal_ring_buffer_generation(self.ringBuffer) == generation
                    && vocal_ring_buffer_available_write(self.ringBuffer) < minWriteFrames
            }
        }
        return isTokenValid(token, generation: generation)
    }

    // MARK: - Core Streaming & Precomputation Loop

    private func runStreamingLoop(startOutputFrame: Int64, generation: UInt64, token: UInt64) {
        guard let reader = try? Stereo44kFileReader(url: sourceURL, targetSampleRate: spec.sampleRate) else {
            vocal_ring_buffer_set_seek_mute(ringBuffer, false)
            notifyStatus(false, error: PipelineError.failedToOpenAudioFile.localizedDescription)
            return
        }

        // Calibrate small MP3/AAC encoder-delay offset if a bypass snapshot arrived
        maybeCalibrateEncoderDelay(reader: reader, token: token, generation: generation)
        guard isTokenValid(token, generation: generation) else { return }

        let rateRatio = spec.sampleRate / outputSampleRate
        let startModelFrame = max(0, Int64((Double(startOutputFrame) * rateRatio).rounded()) + currentDelayOffsetFrames())
        recordRealtimeStartModelFrame(startModelFrame)

        // Fast path: if whole-track instrumental cache is already completed, stream from disk with zero ANE load!
        if let cache = stemCache, cache.isCompleted {
            releaseModelReference()
            streamFromCompletedCache(
                reader: reader,
                cache: cache,
                startModelFrame: startModelFrame,
                startOutputFrame: startOutputFrame,
                generation: generation,
                token: token
            )
            return
        }

        // Run real-time inference inside its own scope so MLMultiArray, outputScratch,
        // and sliding chunk buffers are immediately freed if whole-track cache finishes mid-song.
        if let handoff = runRealtimeInferenceLoop(
            reader: reader,
            startModelFrame: startModelFrame,
            startOutputFrame: startOutputFrame,
            generation: generation,
            token: token
        ) {
            releaseModelReference()
            streamFromCompletedCache(
                reader: reader,
                cache: handoff.cache,
                startModelFrame: handoff.startModelFrame,
                startOutputFrame: handoff.startOutputFrame,
                generation: handoff.generation,
                token: token,
                existingInstResampler: handoff.instResampler,
                existingVocalResampler: handoff.vocalResampler,
                alreadyActive: handoff.alreadyActive
            )
        }
    }

    private struct CompletedCacheHandoff {
        let cache: VocalStemCache
        let startModelFrame: Int64
        let startOutputFrame: Int64
        let generation: UInt64
        let instResampler: StereoRateConverter?
        let vocalResampler: StereoRateConverter?
        let alreadyActive: Bool
    }

    private func runRealtimeInferenceLoop(
        reader: Stereo44kFileReader,
        startModelFrame: Int64,
        startOutputFrame: Int64,
        generation initialGeneration: UInt64,
        token: UInt64
    ) -> CompletedCacheHandoff? {
        var generation = initialGeneration
        guard currentInferenceWorkspace() != nil else {
            if let cache = stemCache, cache.isCompleted {
                return CompletedCacheHandoff(
                    cache: cache,
                    startModelFrame: startModelFrame,
                    startOutputFrame: startOutputFrame,
                    generation: generation,
                    instResampler: nil,
                    vocalResampler: nil,
                    alreadyActive: false
                )
            }
            return nil
        }

        let rateRatio = spec.sampleRate / outputSampleRate
        // Real-time chunked CoreML ANE inference path with sequential sliding-window decoding
        let chunkSamples = (spec.dimT - 1) * spec.hopLength
        let hopSamples = chunkSamples / 2
        let tailKeep = chunkSamples - hopSamples
        var overlapAdder = ChunkOverlapAdder(chunkSize: chunkSamples, trimRatio: 0.10)

        let needsResample = abs(outputSampleRate - spec.sampleRate) > 1.0
        // Separate converters for Inst and Vocals so internal polyphase FIR states never cross-contaminate.
        let instResampler = needsResample ? try? StereoRateConverter(from: spec.sampleRate, to: outputSampleRate) : nil
        let vocalResampler = needsResample ? try? StereoRateConverter(from: spec.sampleRate, to: outputSampleRate) : nil

        var modelCursor = startModelFrame
        var outputFrameCursor = startOutputFrame
        var isFirstChunk = true
        var reportedActive = false
        let totalModelFrames = reader.totalTargetFrames

        // Sliding chunk input buffers (reused across sequential hops so we never seek backwards)
        var chunkL = [Float](repeating: 0, count: chunkSamples)
        var chunkR = [Float](repeating: 0, count: chunkSamples)
        var chunkValidCount = 0

        // Rolling original audio window for exact 0-sample aligned subtraction (`Vocals = Original - Inst`)
        var originalWindowL: [Float] = []
        var originalWindowR: [Float] = []
        var originalReadIndex = 0
        var originalStartFrame: Int64 = startModelFrame

        reader.seek(toModelFrame: modelCursor)

        while isTokenValid(token, generation: generation) {
            // Check for underrun flag raised by C render thread and jump ahead if playback outran us
            if vocal_ring_buffer_take_underrun_flag(ringBuffer) {
                let consumed = vocal_ring_buffer_consumed_frame_index(ringBuffer)
                if consumed > outputFrameCursor + Int64(outputSampleRate * 0.25) {
                    let jumpOut = consumed + Int64(outputSampleRate * 0.5)
                    let jumpModel = max(0, Int64((Double(jumpOut) * rateRatio).rounded()) + currentDelayOffsetFrames())
                    generation = vocal_ring_buffer_reset(ringBuffer, true)
                    modelCursor = jumpModel
                    outputFrameCursor = jumpOut
                    originalStartFrame = jumpModel
                    recordRealtimeStartModelFrame(jumpModel)
                    originalWindowL.removeAll(keepingCapacity: true)
                    originalWindowR.removeAll(keepingCapacity: true)
                    originalReadIndex = 0
                    overlapAdder.reset()
                    isFirstChunk = true
                    reader.seek(toModelFrame: jumpModel)
                }
            }

            // Throttle producer with adaptive backoff so ring buffer stays filled (~6s) with minimal wakeups
            guard waitForRingBufferSpace(
                minWriteFrames: UInt32(outputSampleRate * 1.5),
                token: token,
                generation: generation
            ) else { return nil }

            // If background precomputation finished the whole-track cache, seamlessly hand off to disk streaming.
            if let cache = stemCache, cache.isCompleted {
                return CompletedCacheHandoff(
                    cache: cache,
                    startModelFrame: originalStartFrame,
                    startOutputFrame: outputFrameCursor,
                    generation: generation,
                    instResampler: instResampler,
                    vocalResampler: vocalResampler,
                    alreadyActive: reportedActive
                )
            }

            // Fast partial-cache hit: if we jumped into a region already cached on disk, stream cached blocks without ANE!
            if isFirstChunk,
               let cache = stemCache,
               cache.containsRange(modelCursor, count: 16_384),
               let inst = cache.read(fromFrame: modelCursor, frameCount: 16_384) {
                let orig = reader.readSequential(count: inst.left.count)
                if orig.validCount > 0 {
                    let count = min(orig.validCount, inst.left.count)
                    var vocL = [Float](repeating: 0, count: count)
                    var vocR = [Float](repeating: 0, count: count)
                    // vDSP_vsub(B, 1, A, 1, C, 1, N) computes C = A - B
                    vDSP_vsub(inst.left, 1, orig.left, 1, &vocL, 1, vDSP_Length(count))
                    vDSP_vsub(inst.right, 1, orig.right, 1, &vocR, 1, vDSP_Length(count))

                    let outInst: (left: [Float], right: [Float])
                    let outVoc: (left: [Float], right: [Float])
                    if let instResampler, let vocalResampler {
                        outInst = instResampler.convert(left: Array(inst.left.prefix(count)), right: Array(inst.right.prefix(count)))
                        outVoc = vocalResampler.convert(left: vocL, right: vocR)
                    } else {
                        outInst = (Array(inst.left.prefix(count)), Array(inst.right.prefix(count)))
                        outVoc = (vocL, vocR)
                    }

                    writeBlockingToRingBuffer(
                        instL: outInst.left,
                        instR: outInst.right,
                        vocalL: outVoc.left,
                        vocalR: outVoc.right,
                        startOutputFrame: &outputFrameCursor,
                        generation: generation,
                        token: token
                    )
                    if !reportedActive {
                        reportedActive = true
                        notifyStatus(true)
                    }
                    modelCursor += Int64(count)
                    originalStartFrame = modelCursor
                    if modelCursor >= totalModelFrames {
                        markRealtimeEOFAndSchedulePrecompute(reachedEOFFrame: originalStartFrame)
                        break
                    }
                    continue
                } else {
                    markRealtimeEOFAndSchedulePrecompute(reachedEOFFrame: originalStartFrame)
                    break
                }
            }

            // Decode sequentially: first chunk reads full `chunkSamples`, subsequent chunks slide by `hopSamples`
            if isFirstChunk {
                let firstRead = reader.readSequential(count: chunkSamples)
                guard firstRead.validCount > 0 else {
                    vocal_ring_buffer_set_seek_mute(ringBuffer, false)
                    markRealtimeEOFAndSchedulePrecompute(reachedEOFFrame: originalStartFrame)
                    break
                }
                chunkL = firstRead.left
                chunkR = firstRead.right
                chunkValidCount = firstRead.validCount

                originalWindowL = Array(chunkL.prefix(chunkValidCount))
                originalWindowR = Array(chunkR.prefix(chunkValidCount))
                originalReadIndex = 0
                originalStartFrame = modelCursor
            } else {
                // Slide previous chunk's second half into the leading `tailKeep` samples
                let retained = max(0, min(tailKeep, chunkValidCount - hopSamples))
                if retained > 0 {
                    chunkL.withUnsafeMutableBufferPointer { buf in
                        let base = buf.baseAddress!
                        memmove(base, base.advanced(by: hopSamples), retained * MemoryLayout<Float>.size)
                    }
                    chunkR.withUnsafeMutableBufferPointer { buf in
                        let base = buf.baseAddress!
                        memmove(base, base.advanced(by: hopSamples), retained * MemoryLayout<Float>.size)
                    }
                }
                let nextHop = reader.readSequential(count: hopSamples)
                let newValid = retained + nextHop.validCount
                guard newValid > 0 else {
                    markRealtimeEOFAndSchedulePrecompute(reachedEOFFrame: originalStartFrame)
                    break
                }
                if nextHop.validCount > 0 {
                    chunkL.withUnsafeMutableBufferPointer { dst in
                        nextHop.left.withUnsafeBufferPointer { src in
                            dst.baseAddress!.advanced(by: retained).update(from: src.baseAddress!, count: nextHop.validCount)
                        }
                    }
                    chunkR.withUnsafeMutableBufferPointer { dst in
                        nextHop.right.withUnsafeBufferPointer { src in
                            dst.baseAddress!.advanced(by: retained).update(from: src.baseAddress!, count: nextHop.validCount)
                        }
                    }
                    originalWindowL.append(contentsOf: nextHop.left.prefix(nextHop.validCount))
                    originalWindowR.append(contentsOf: nextHop.right.prefix(nextHop.validCount))
                }
                if newValid < chunkSamples {
                    let zeroCount = vDSP_Length(chunkSamples - newValid)
                    chunkL.withUnsafeMutableBufferPointer { vDSP_vclr($0.baseAddress!.advanced(by: newValid), 1, zeroCount) }
                    chunkR.withUnsafeMutableBufferPointer { vDSP_vclr($0.baseAddress!.advanced(by: newValid), 1, zeroCount) }
                }
                chunkValidCount = newValid
            }

            let isLastChunk = (modelCursor + Int64(chunkValidCount) >= totalModelFrames) || (chunkValidCount < chunkSamples)

            if isTokenValid(token, generation: generation), let cache = stemCache, cache.isCompleted {
                return CompletedCacheHandoff(
                    cache: cache,
                    startModelFrame: originalStartFrame,
                    startOutputFrame: outputFrameCursor,
                    generation: generation,
                    instResampler: instResampler,
                    vocalResampler: vocalResampler,
                    alreadyActive: reportedActive
                )
            }

            // CoreML inference on ANE
            guard let separatedChunk = runModelChunk(
                left: chunkL,
                right: chunkR,
                isRealtime: true,
                shouldAbort: { [weak self] in
                    guard let self else { return true }
                    return !self.isTokenValid(token, generation: generation)
                }
            ) else {
                guard isTokenValid(token, generation: generation) else { return nil }
                if let cache = stemCache, cache.isCompleted {
                    return CompletedCacheHandoff(
                        cache: cache,
                        startModelFrame: originalStartFrame,
                        startOutputFrame: outputFrameCursor,
                        generation: generation,
                        instResampler: instResampler,
                        vocalResampler: vocalResampler,
                        alreadyActive: reportedActive
                    )
                }
                vocal_ring_buffer_set_seek_mute(ringBuffer, false)
                notifyStatus(false, error: "模型推理失败")
                return nil
            }

            guard isTokenValid(token, generation: generation) else { return nil }

            let combined = overlapAdder.push(
                left: separatedChunk.left,
                right: separatedChunk.right,
                isFirstChunk: isFirstChunk,
                isLastChunk: isLastChunk,
                validInputSamples: chunkValidCount
            )

            let emitCount = combined.left.count
            if emitCount > 0 {
                let remainingOrig = originalWindowL.count - originalReadIndex
                let alignedCount = min(emitCount, remainingOrig)
                guard alignedCount > 0 else {
                    if isLastChunk {
                        markRealtimeEOFAndSchedulePrecompute(reachedEOFFrame: originalStartFrame)
                        break
                    }
                    modelCursor += Int64(hopSamples)
                    isFirstChunk = false
                    continue
                }
                let emittedModelFrame = originalStartFrame
                originalStartFrame += Int64(alignedCount)

                // Vectorized 0-sample aligned stem derivation
                var instL = [Float](repeating: 0, count: alignedCount)
                var instR = [Float](repeating: 0, count: alignedCount)
                var vocL = [Float](repeating: 0, count: alignedCount)
                var vocR = [Float](repeating: 0, count: alignedCount)

                let n = vDSP_Length(alignedCount)
                originalWindowL.withUnsafeBufferPointer { origLBuf in
                    originalWindowR.withUnsafeBufferPointer { origRBuf in
                        let oL = origLBuf.baseAddress!.advanced(by: originalReadIndex)
                        let oR = origRBuf.baseAddress!.advanced(by: originalReadIndex)
                        switch spec.outputStem {
                        case .instrumental:
                            instL.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: combined.left, count: alignedCount) }
                            instR.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: combined.right, count: alignedCount) }
                            // vDSP_vsub(B, 1, A, 1, C, 1, N) computes C = A - B
                            vDSP_vsub(instL, 1, oL, 1, &vocL, 1, n)
                            vDSP_vsub(instR, 1, oR, 1, &vocR, 1, n)
                        case .vocals:
                            vocL.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: combined.left, count: alignedCount) }
                            vocR.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: combined.right, count: alignedCount) }
                            vDSP_vsub(vocL, 1, oL, 1, &instL, 1, n)
                            vDSP_vsub(vocR, 1, oR, 1, &instR, 1, n)
                        }
                    }
                }

                originalReadIndex += alignedCount
                if originalReadIndex >= chunkSamples {
                    originalWindowL.removeFirst(originalReadIndex)
                    originalWindowR.removeFirst(originalReadIndex)
                    originalReadIndex = 0
                }

                // Persist separated Inst into temporary whole-track stem cache
                stemCache?.write(left: instL, right: instR, atFrame: emittedModelFrame)

                // Resample to AudioPlayer native rate if track is 48kHz / 96kHz Hi-Res
                let outInst: (left: [Float], right: [Float])
                let outVoc: (left: [Float], right: [Float])
                if let instResampler, let vocalResampler {
                    outInst = instResampler.convert(left: instL, right: instR)
                    outVoc = vocalResampler.convert(left: vocL, right: vocR)
                } else {
                    outInst = (instL, instR)
                    outVoc = (vocL, vocR)
                }

                writeBlockingToRingBuffer(
                    instL: outInst.left,
                    instR: outInst.right,
                    vocalL: outVoc.left,
                    vocalR: outVoc.right,
                    startOutputFrame: &outputFrameCursor,
                    generation: generation,
                    token: token
                )

                if !reportedActive {
                    reportedActive = true
                    notifyStatus(true)
                }
                if isFirstChunk && startModelFrame > 0 {
                    scheduleWholeTrackPrecomputeIfNeeded()
                }
            }

            if isLastChunk {
                markRealtimeEOFAndSchedulePrecompute(reachedEOFFrame: originalStartFrame)
                break
            }

            modelCursor += Int64(hopSamples)
            isFirstChunk = false
        }
        return nil
    }

    private func markRealtimeEOFAndSchedulePrecompute(reachedEOFFrame: Int64) {
        let eofFrame = max(0, reachedEOFFrame)
        stateLock.lock()
        realtimeReachedEOF = true
        if let existing = actualEOFFrame {
            actualEOFFrame = min(existing, eofFrame)
        } else {
            actualEOFFrame = eofFrame
        }
        let effectiveEOF = actualEOFFrame ?? eofFrame
        stateLock.broadcast()
        stateLock.unlock()

        if let cache = stemCache, !cache.isCompleted, effectiveEOF > 0 {
            if cache.firstMissingRange(upTo: effectiveEOF) == nil {
                cache.markCompleted(totalWrittenFrames: effectiveEOF)
                releaseModelReference()
                return
            }
        }
        scheduleWholeTrackPrecomputeIfNeeded()
    }

    private func streamFromCompletedCache(
        reader: Stereo44kFileReader,
        cache: VocalStemCache,
        startModelFrame: Int64,
        startOutputFrame: Int64,
        generation: UInt64,
        token: UInt64,
        existingInstResampler: StereoRateConverter? = nil,
        existingVocalResampler: StereoRateConverter? = nil,
        alreadyActive: Bool = false
    ) {
        let blockSize = 16_384
        var modelCursor = startModelFrame
        var outputCursor = startOutputFrame
        let needsResample = abs(outputSampleRate - spec.sampleRate) > 1.0
        let instResampler = existingInstResampler ?? (needsResample ? try? StereoRateConverter(from: spec.sampleRate, to: outputSampleRate) : nil)
        let vocalResampler = existingVocalResampler ?? (needsResample ? try? StereoRateConverter(from: spec.sampleRate, to: outputSampleRate) : nil)

        reader.seek(toModelFrame: modelCursor)
        if !alreadyActive {
            notifyStatus(true)
        }

        var vocL = [Float](repeating: 0, count: blockSize)
        var vocR = [Float](repeating: 0, count: blockSize)

        while isTokenValid(token, generation: generation) {
            guard waitForRingBufferSpace(
                minWriteFrames: UInt32(outputSampleRate * 1.0),
                token: token,
                generation: generation
            ) else { return }

            let orig = reader.readSequential(count: blockSize)
            guard orig.validCount > 0,
                  let inst = cache.read(fromFrame: modelCursor, frameCount: orig.validCount) else {
                vocal_ring_buffer_set_seek_mute(ringBuffer, false)
                break
            }

            let count = min(orig.validCount, inst.left.count)
            if vocL.count != count {
                vocL = [Float](repeating: 0, count: count)
                vocR = [Float](repeating: 0, count: count)
            }
            vDSP_vsub(inst.left, 1, orig.left, 1, &vocL, 1, vDSP_Length(count))
            vDSP_vsub(inst.right, 1, orig.right, 1, &vocR, 1, vDSP_Length(count))

            let instSliceL = inst.left.count == count ? inst.left : Array(inst.left.prefix(count))
            let instSliceR = inst.right.count == count ? inst.right : Array(inst.right.prefix(count))

            let outInst: (left: [Float], right: [Float])
            let outVoc: (left: [Float], right: [Float])
            if let instResampler, let vocalResampler {
                outInst = instResampler.convert(left: instSliceL, right: instSliceR)
                outVoc = vocalResampler.convert(left: vocL, right: vocR)
            } else {
                outInst = (instSliceL, instSliceR)
                outVoc = (vocL, vocR)
            }

            writeBlockingToRingBuffer(
                instL: outInst.left,
                instR: outInst.right,
                vocalL: outVoc.left,
                vocalR: outVoc.right,
                startOutputFrame: &outputCursor,
                generation: generation,
                token: token
            )
            modelCursor += Int64(count)
        }
    }

    /// Background gap backfill: fills ONLY uncomputed gaps behind the active real-time
    /// playhead (or remaining gaps after real-time EOF), never racing ahead of real-time
    /// streaming and never running while backgrounded on iOS or under thermal pressure.
    private func scheduleWholeTrackPrecomputeIfNeeded() {
        guard let cache = stemCache, !cache.isCompleted else { return }
        stateLock.lock()
        guard isPrecomputePermittedLocked(), !precomputeScheduled else {
            stateLock.unlock()
            return
        }
        let eof = realtimeReachedEOF
        let knownEOF = actualEOFFrame
        let startFrame = realtimeStartModelFrame
        stateLock.unlock()

        let tentativeLimit = knownEOF.map { min(cache.totalFrames, $0) } ?? cache.totalFrames
        let upperBound = eof ? tentativeLimit : min(tentativeLimit, startFrame)
        guard upperBound > 0, cache.firstMissingRange(upTo: upperBound) != nil else {
            return
        }

        stateLock.lock()
        guard isPrecomputePermittedLocked(), !precomputeScheduled, !cache.isCompleted else {
            stateLock.unlock()
            return
        }
        precomputeScheduled = true
        stateLock.unlock()

        Self.sharedPrecomputeQueue.async { [weak self] in
            #if DEBUG
            pthread_setname_np("coda.vocal.precompute")
            defer { pthread_setname_np("") }
            #endif
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.precomputeScheduled = false
                self.stateLock.unlock()
            }
            autoreleasepool {
                self.runWholeTrackPrecompute(cache: cache)
            }
        }
    }

    private func runWholeTrackPrecompute(cache: VocalStemCache) {
        guard isPrecomputePermitted(), !cache.isCompleted else { return }
        let initialBound = precomputeUpperBound(total: cache.totalFrames)
        guard initialBound > 0, cache.firstMissingRange(upTo: initialBound) != nil else { return }

        guard let reader = try? Stereo44kFileReader(url: sourceURL, targetSampleRate: spec.sampleRate),
              let precomputeWorkspace = try? InferenceWorkspace(spec: spec) else {
            return
        }

        let chunkSamples = (spec.dimT - 1) * spec.hopLength
        let hopSamples = chunkSamples / 2
        let tailKeep = chunkSamples - hopSamples
        var effectiveTotal = reader.totalTargetFrames
        let cushionFrames = UInt32(outputSampleRate * 4.5)

        // Reuse overlap-adder weights and chunk buffers across gaps so we never
        // recompute cosine tables or reallocate 2 MB buffers per iteration.
        var adder = ChunkOverlapAdder(chunkSize: chunkSamples, trimRatio: 0.10)
        var chunkL = [Float](repeating: 0, count: chunkSamples)
        var chunkR = [Float](repeating: 0, count: chunkSamples)
        var origWinL: [Float] = []
        var origWinR: [Float] = []
        var previousGap: Range<Int64>?

        while isPrecomputePermitted() && !cache.isCompleted {
            let upperBound = precomputeUpperBound(total: effectiveTotal)
            guard upperBound > 0, let gap = cache.firstMissingRange(upTo: upperBound) else {
                if isRealtimeEOF() {
                    let completionLimit = effectiveEOFFrame(total: effectiveTotal)
                    if completionLimit > 0, cache.firstMissingRange(upTo: completionLimit) == nil {
                        cache.markCompleted(totalWrittenFrames: completionLimit)
                        releaseModelReference()
                    }
                }
                break
            }
            // Hard progress guard: never re-attempt the exact same gap.
            if gap == previousGap {
                break
            }
            previousGap = gap

            // Fill this contiguous missing gap `[gap.lowerBound ..< gap.upperBound)` sequentially
            adder.reset()
            var cursor = gap.lowerBound
            var writtenCursor = gap.lowerBound
            var isFirst = true
            var chunkValidCount = 0
            origWinL.removeAll(keepingCapacity: true)
            origWinR.removeAll(keepingCapacity: true)
            var origReadIdx = 0
            var hitFileEOF = false
            var wroteFramesInGap = false

            reader.seek(toModelFrame: cursor)

            while isPrecomputePermitted() && !cache.isCompleted && writtenCursor < gap.upperBound {
                // Never compete with real-time ANE inference unless ring buffer has >= 4.5s cushion or EOF
                while isPrecomputePermitted() &&
                      !isRealtimeEOF() &&
                      vocal_ring_buffer_available_read(ringBuffer) < cushionFrames {
                    waitOnStateCondition(forTimeInterval: 0.15) {
                        self.isPrecomputePermittedLocked()
                            && !self.realtimeReachedEOF
                            && vocal_ring_buffer_available_read(self.ringBuffer) < cushionFrames
                    }
                }
                guard isPrecomputePermitted(), !cache.isCompleted else { return }

                if isFirst {
                    let read = reader.readSequential(count: chunkSamples)
                    guard read.validCount > 0 else {
                        hitFileEOF = true
                        break
                    }
                    chunkL = read.left
                    chunkR = read.right
                    chunkValidCount = read.validCount
                    if spec.outputStem == .vocals {
                        origWinL = Array(chunkL.prefix(chunkValidCount))
                        origWinR = Array(chunkR.prefix(chunkValidCount))
                        origReadIdx = 0
                    }
                } else {
                    let retained = max(0, min(tailKeep, chunkValidCount - hopSamples))
                    if retained > 0 {
                        chunkL.withUnsafeMutableBufferPointer { buf in
                            let base = buf.baseAddress!
                            memmove(base, base.advanced(by: hopSamples), retained * MemoryLayout<Float>.size)
                        }
                        chunkR.withUnsafeMutableBufferPointer { buf in
                            let base = buf.baseAddress!
                            memmove(base, base.advanced(by: hopSamples), retained * MemoryLayout<Float>.size)
                        }
                    }
                    let nextHop = reader.readSequential(count: hopSamples)
                    let newValid = retained + nextHop.validCount
                    guard newValid > 0 else {
                        hitFileEOF = true
                        break
                    }
                    if nextHop.validCount > 0 {
                        chunkL.withUnsafeMutableBufferPointer { dst in
                            nextHop.left.withUnsafeBufferPointer { src in
                                dst.baseAddress!.advanced(by: retained).update(from: src.baseAddress!, count: nextHop.validCount)
                            }
                        }
                        chunkR.withUnsafeMutableBufferPointer { dst in
                            nextHop.right.withUnsafeBufferPointer { src in
                                dst.baseAddress!.advanced(by: retained).update(from: src.baseAddress!, count: nextHop.validCount)
                            }
                        }
                        if spec.outputStem == .vocals {
                            origWinL.append(contentsOf: nextHop.left.prefix(nextHop.validCount))
                            origWinR.append(contentsOf: nextHop.right.prefix(nextHop.validCount))
                        }
                    }
                    if newValid < chunkSamples {
                        let zeroCount = vDSP_Length(chunkSamples - newValid)
                        chunkL.withUnsafeMutableBufferPointer { vDSP_vclr($0.baseAddress!.advanced(by: newValid), 1, zeroCount) }
                        chunkR.withUnsafeMutableBufferPointer { vDSP_vclr($0.baseAddress!.advanced(by: newValid), 1, zeroCount) }
                    }
                    chunkValidCount = newValid
                }

                let reachesGapEnd = cursor + Int64(chunkValidCount) >= gap.upperBound
                let truncatedByEOF = chunkValidCount < chunkSamples && !reachesGapEnd
                let isLast = reachesGapEnd || (cursor + Int64(chunkValidCount) >= effectiveTotal) || (chunkValidCount < chunkSamples)

                guard let separated = runModelChunk(
                    left: chunkL,
                    right: chunkR,
                    workspaceOverride: precomputeWorkspace,
                    isRealtime: false,
                    shouldAbort: { [weak self] in
                        guard let self else { return true }
                        return !self.isPrecomputePermitted() || cache.isCompleted
                    }
                ) else { return }

                let validForPush = isLast
                    ? min(chunkValidCount, Int(max(0, min(gap.upperBound, effectiveTotal) - cursor)))
                    : chunkValidCount
                let combined = adder.push(
                    left: separated.left,
                    right: separated.right,
                    isFirstChunk: isFirst,
                    isLastChunk: isLast,
                    validInputSamples: validForPush
                )

                if !combined.left.isEmpty {
                    let count = Int(min(Int64(combined.left.count), max(0, gap.upperBound - writtenCursor)))
                    if count > 0 {
                        if spec.outputStem == .instrumental {
                            let outL = count == combined.left.count ? combined.left : Array(combined.left.prefix(count))
                            let outR = count == combined.right.count ? combined.right : Array(combined.right.prefix(count))
                            guard cache.write(left: outL, right: outR, atFrame: writtenCursor) else {
                                return
                            }
                            writtenCursor += Int64(count)
                            wroteFramesInGap = true
                        } else {
                            let availOrig = origWinL.count - origReadIdx
                            let n = min(count, availOrig)
                            if n > 0 {
                                var instL = [Float](repeating: 0, count: n)
                                var instR = [Float](repeating: 0, count: n)
                                origWinL.withUnsafeBufferPointer { oLBuf in
                                    origWinR.withUnsafeBufferPointer { oRBuf in
                                        vDSP_vsub(combined.left, 1, oLBuf.baseAddress!.advanced(by: origReadIdx), 1, &instL, 1, vDSP_Length(n))
                                        vDSP_vsub(combined.right, 1, oRBuf.baseAddress!.advanced(by: origReadIdx), 1, &instR, 1, vDSP_Length(n))
                                    }
                                }
                                guard cache.write(left: instL, right: instR, atFrame: writtenCursor) else {
                                    return
                                }
                                origReadIdx += n
                                if origReadIdx >= chunkSamples {
                                    origWinL.removeFirst(origReadIdx)
                                    origWinR.removeFirst(origReadIdx)
                                    origReadIdx = 0
                                }
                                writtenCursor += Int64(n)
                                wroteFramesInGap = true
                            }
                        }
                    }
                }

                if isLast {
                    if truncatedByEOF {
                        hitFileEOF = true
                    }
                    break
                }
                cursor += Int64(hopSamples)
                isFirst = false
                // Thermal-aware cooperative yield so gap backfill stays cool and never
                // competes with UI rendering. Wakes immediately on stop or backgrounding.
                let yieldInterval = precomputeYieldInterval()
                waitOnStateCondition(forTimeInterval: yieldInterval) {
                    self.isPrecomputePermittedLocked() && !cache.isCompleted
                }
            }

            if hitFileEOF {
                recordActualEOFFrame(writtenCursor)
                effectiveTotal = min(effectiveTotal, writtenCursor)
                if effectiveTotal > 0, cache.firstMissingRange(upTo: effectiveTotal) == nil {
                    cache.markCompleted(totalWrittenFrames: effectiveTotal)
                    releaseModelReference()
                    break
                }
            }
            if !wroteFramesInGap {
                break
            }
        }
        if cache.isCompleted {
            releaseModelReference()
        }
    }

    private func runModelChunk(
        left: [Float],
        right: [Float],
        workspaceOverride: InferenceWorkspace? = nil,
        isRealtime: Bool = true,
        shouldAbort: (() -> Bool)? = nil
    ) -> (left: [Float], right: [Float])? {
        if shouldAbort?() == true { return nil }
        guard let activeModel = currentModel(),
              let workspace = workspaceOverride ?? currentInferenceWorkspace() else { return nil }

        let proc = workspace.stft
        let inputArray = workspace.inputArray
        let ptr = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        var nyq: (left: [Float], right: [Float])? = nil

        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                proc.stftStereo(left: lBuf, right: rBuf, into: ptr, keepNyquist: &nyq)
            }
        }

        return autoreleasepool {
            guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
                spec.inputName: MLFeatureValue(multiArray: inputArray)
            ]) else {
                return nil
            }
            if shouldAbort?() == true { return nil }

            // Serialize only the CoreML prediction itself so STFT/iSTFT never
            // stall real-time streaming behind background precomputation.
            Self.predictionCondition.lock()
            if isRealtime {
                Self.waitingRealtimePredictions += 1
                while Self.predictionInFlight {
                    if shouldAbort?() == true {
                        Self.waitingRealtimePredictions -= 1
                        Self.predictionCondition.broadcast()
                        Self.predictionCondition.unlock()
                        return nil
                    }
                    _ = Self.predictionCondition.wait(until: Date(timeIntervalSinceNow: 0.05))
                }
                Self.waitingRealtimePredictions -= 1
                if shouldAbort?() == true {
                    Self.predictionCondition.broadcast()
                    Self.predictionCondition.unlock()
                    return nil
                }
                Self.predictionInFlight = true
            } else {
                while Self.predictionInFlight || Self.waitingRealtimePredictions > 0 {
                    if shouldAbort?() == true {
                        Self.predictionCondition.unlock()
                        return nil
                    }
                    _ = Self.predictionCondition.wait(until: Date(timeIntervalSinceNow: 0.05))
                }
                if shouldAbort?() == true {
                    Self.predictionCondition.unlock()
                    return nil
                }
                Self.predictionInFlight = true
            }
            Self.predictionCondition.unlock()

            let output = {
                defer {
                    Self.predictionCondition.lock()
                    Self.predictionInFlight = false
                    Self.predictionCondition.broadcast()
                    Self.predictionCondition.unlock()
                }
                return try? activeModel.prediction(from: provider)
            }()

            if shouldAbort?() == true { return nil }
            guard let outArray = output?.featureValue(for: spec.outputName)?.multiArrayValue else {
                return nil
            }

            let expectedCount = 4 * spec.dimF * spec.dimT
            guard outArray.count >= expectedCount else { return nil }
            let strides = outArray.strides.map(\.intValue)
            let shape = outArray.shape.map(\.intValue)
            let isContiguous4D: Bool = {
                guard shape.count == 4, strides.count == 4,
                      shape[0] == 1, shape[1] == 4, shape[2] == spec.dimF, shape[3] == spec.dimT else {
                    return shape.reduce(1, *) == expectedCount && strides.last == 1
                }
                return strides[3] == 1
                    && strides[2] == spec.dimT
                    && strides[1] == spec.dimF * spec.dimT
            }()

            if isContiguous4D {
                switch outArray.dataType {
                case .float32:
                    return outArray.withUnsafeBytes { rawBuf in
                        guard rawBuf.count >= expectedCount * MemoryLayout<Float>.stride,
                              let base = rawBuf.baseAddress?.assumingMemoryBound(to: Float.self) else {
                            return nil
                        }
                        return proc.istftStereo(from: base, nyquist: nil, compensate: spec.compensate)
                    }
                case .float16:
                    if workspace.outputScratch.count != expectedCount {
                        workspace.outputScratch = [Float](repeating: 0, count: expectedCount)
                    }
                    let ok: Bool = outArray.withUnsafeBytes { rawBuf in
                        guard rawBuf.count >= expectedCount * MemoryLayout<UInt16>.size,
                              let srcBase = rawBuf.baseAddress else { return false }
                        workspace.outputScratch.withUnsafeMutableBufferPointer { dstBuf in
                            guard let dstBase = dstBuf.baseAddress else { return }
                            var srcBuf = vImage_Buffer(
                                data: UnsafeMutableRawPointer(mutating: srcBase),
                                height: 1,
                                width: vImagePixelCount(expectedCount),
                                rowBytes: expectedCount * MemoryLayout<UInt16>.size
                            )
                            var dstVImg = vImage_Buffer(
                                data: dstBase,
                                height: 1,
                                width: vImagePixelCount(expectedCount),
                                rowBytes: expectedCount * MemoryLayout<Float>.size
                            )
                            vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstVImg, 0)
                        }
                        return true
                    }
                    guard ok else { return nil }
                    return proc.istftStereo(from: workspace.outputScratch, compensate: spec.compensate)
                default:
                    break
                }
            }

            if workspace.outputScratch.count != expectedCount {
                workspace.outputScratch = [Float](repeating: 0, count: expectedCount)
            }
            if shape.count == 4, strides.count == 4,
               shape[1] == 4, shape[2] == spec.dimF, shape[3] == spec.dimT {
                var dstIdx = 0
                for c in 0..<4 {
                    let cOff = c * strides[1]
                    for f in 0..<spec.dimF {
                        let cfOff = cOff + f * strides[2]
                        for t in 0..<spec.dimT {
                            workspace.outputScratch[dstIdx] = outArray[cfOff + t * strides[3]].floatValue
                            dstIdx += 1
                        }
                    }
                }
            } else {
                for i in 0..<expectedCount {
                    workspace.outputScratch[i] = outArray[i].floatValue
                }
            }
            return proc.istftStereo(from: workspace.outputScratch, compensate: spec.compensate)
        }
    }

    private func writeBlockingToRingBuffer(
        instL: [Float],
        instR: [Float],
        vocalL: [Float],
        vocalR: [Float],
        startOutputFrame: inout Int64,
        generation: UInt64,
        token: UInt64
    ) {
        let total = min(instL.count, instR.count, vocalL.count, vocalR.count)
        var offset = 0
        while offset < total && isTokenValid(token, generation: generation) {
            let remaining = UInt32(total - offset)
            let written: UInt32 = instL.withUnsafeBufferPointer { iL in
                instR.withUnsafeBufferPointer { iR in
                    vocalL.withUnsafeBufferPointer { vL in
                        vocalR.withUnsafeBufferPointer { vR in
                            vocal_ring_buffer_write(
                                ringBuffer,
                                iL.baseAddress!.advanced(by: offset),
                                iR.baseAddress!.advanced(by: offset),
                                vL.baseAddress!.advanced(by: offset),
                                vR.baseAddress!.advanced(by: offset),
                                remaining,
                                startOutputFrame,
                                generation
                            )
                        }
                    }
                }
            }
            if written > 0 {
                offset += Int(written)
                startOutputFrame += Int64(written)
            } else {
                waitOnStateCondition(forTimeInterval: 0.015) {
                    !self.isStopped
                        && self.currentTaskToken == token
                        && vocal_ring_buffer_generation(self.ringBuffer) == generation
                        && vocal_ring_buffer_available_write(self.ringBuffer) == 0
                }
            }
        }
    }

    private func maybeCalibrateEncoderDelay(reader: Stereo44kFileReader, token: UInt64, generation: UInt64) {
        let snap = calibrationSnapshot()
        guard !snap.hasCalibratedDelay else { return }
        var snapshot = [Float](repeating: 0, count: 2048)
        var snapStartOutFrame: Int64 = 0
        var captured: UInt32 = 0

        // Wait up to ~80ms for one render callback to populate the bypass snapshot
        for _ in 0..<8 {
            guard isTokenValid(token, generation: generation) else { return }
            captured = snapshot.withUnsafeMutableBufferPointer { buf in
                vocal_ring_buffer_read_bypass_snapshot(ringBuffer, buf.baseAddress!, UInt32(buf.count), &snapStartOutFrame)
            }
            if captured > 0 || !isTokenValid(token, generation: generation) { break }
            waitOnStateCondition(forTimeInterval: 0.010) {
                !self.isStopped
                    && self.currentTaskToken == token
                    && vocal_ring_buffer_generation(self.ringBuffer) == generation
            }
        }
        guard captured >= 512, isTokenValid(token, generation: generation) else { return }
        let probeOut = Array(snapshot.prefix(Int(captured)))

        // Resample probe to model sample rate if AudioPlayer runs at 48/96kHz
        let probe44k: [Float]
        if abs(outputSampleRate - spec.sampleRate) > 1.0,
           let conv = try? StereoRateConverter(from: outputSampleRate, to: spec.sampleRate) {
            probe44k = conv.convert(left: probeOut, right: probeOut).left
        } else {
            probe44k = probeOut
        }

        let rateRatio = spec.sampleRate / outputSampleRate
        let centerModelFrame = Int64((Double(snapStartOutFrame) * rateRatio).rounded())
        let maxLag = snap.calibrationSearchLag
        let refStart = max(0, centerModelFrame - Int64(maxLag))
        let refLen = probe44k.count + maxLag * 2
        let refChunk = reader.readChunk(fromModelFrame: refStart, count: refLen)
        guard refChunk.validCount >= probe44k.count, isTokenValid(token, generation: generation) else { return }

        var refMono = [Float](repeating: 0, count: refChunk.validCount)
        var half: Float = 0.5
        vDSP_vadd(refChunk.left, 1, refChunk.right, 1, &refMono, 1, vDSP_Length(refChunk.validCount))
        refMono.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_vsmul(ptr, 1, &half, ptr, 1, vDSP_Length(refChunk.validCount))
        }

        let expectedRefOffset = Int(centerModelFrame - refStart)
        let lag = DelayAlignmentEstimator.estimateLag(
            probe: probe44k,
            reference: refMono,
            referenceStartOffset: expectedRefOffset,
            maxLag: maxLag
        )
        stateLock.lock()
        if !isStopped && currentTaskToken == token {
            calibration.delayOffsetFrames = Int64(lag)
            calibration.hasCalibratedDelay = true
        }
        stateLock.unlock()
    }
}

// MARK: - Local File 44.1kHz Stereo Sequential Reader & Resampler Helpers

private final class Stereo44kFileReader {
    private var file: AVAudioFile
    private let fileURL: URL
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private let sourceSampleRate: Double
    private let targetSampleRate: Double
    let totalTargetFrames: Int64

    // Reusable decode buffers (avoid per-chunk AVAudioPCMBuffer allocations)
    private let directBuffer: AVAudioPCMBuffer?
    private let converterInputBuffer: AVAudioPCMBuffer?
    private let converterOutputBuffer: AVAudioPCMBuffer?
    // Leftover frames when AVAudioConverter emits slightly more than `count` on a 48/96kHz track
    private var pendingL: [Float] = []
    private var pendingR: [Float] = []
    private var pendingReadIdx: Int = 0

    init(url: URL, targetSampleRate: Double) throws {
        let file = try AVAudioFile(forReading: url)
        self.file = file
        self.fileURL = url
        self.sourceSampleRate = file.processingFormat.sampleRate
        self.targetSampleRate = targetSampleRate
        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 2,
            interleaved: false
        ) else {
            throw VocalSeparationPipeline.PipelineError.failedToCreateConverter
        }
        self.targetFormat = fmt

        if abs(sourceSampleRate - targetSampleRate) > 1.0 || file.processingFormat.channelCount != 2 || file.processingFormat.isInterleaved {
            guard let conv = AVAudioConverter(from: file.processingFormat, to: fmt) else {
                throw VocalSeparationPipeline.PipelineError.failedToCreateConverter
            }
            conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            self.converter = conv
            self.directBuffer = nil
            self.converterInputBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384)
            self.converterOutputBuffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 16_384)
        } else {
            self.converter = nil
            self.directBuffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 32_768)
            self.converterInputBuffer = nil
            self.converterOutputBuffer = nil
        }

        let ratio = targetSampleRate / max(sourceSampleRate, 1)
        self.totalTargetFrames = Int64((Double(file.length) * ratio).rounded())
    }

    /// Seeks once to `modelFrame` and resets any internal resampler state.
    func seek(toModelFrame modelFrame: Int64) {
        let sourceRatio = sourceSampleRate / targetSampleRate
        let sourceStart = max(0, min(file.length, Int64((Double(modelFrame) * sourceRatio).rounded())))
        seekFileAccurately(to: sourceStart)
        converter?.reset()
        pendingL.removeAll(keepingCapacity: true)
        pendingR.removeAll(keepingCapacity: true)
        pendingReadIdx = 0
    }

    /// Reads `count` stereo 44.1kHz frames sequentially from the current file position (zero backward seeks).
    func readSequential(count: Int) -> (left: [Float], right: [Float], validCount: Int) {
        var left = [Float](repeating: 0, count: count)
        var right = [Float](repeating: 0, count: count)
        guard count > 0 else { return (left, right, 0) }

        if converter == nil {
            guard file.framePosition < file.length, let buffer = directBuffer else {
                return (left, right, 0)
            }
            var produced = 0
            // Loop reads because AVAudioFile on compressed codecs (MP3/M4A/FLAC) can return short reads.
            while produced < count {
                let want = AVAudioFrameCount(min(count - produced, Int(buffer.frameCapacity)))
                buffer.frameLength = 0
                do {
                    try file.read(into: buffer, frameCount: want)
                } catch {
                    break
                }
                let got = Int(buffer.frameLength)
                guard got > 0 else { break }
                if let ch = buffer.floatChannelData {
                    left.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress?.advanced(by: produced).update(from: ch[0], count: got)
                    }
                    right.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress?.advanced(by: produced).update(from: ch[1], count: got)
                    }
                }
                produced += got
            }
            return (left, right, produced)
        }

        var produced = 0
        // Drain any leftover converted frames first so sequential reads stay sample-contiguous
        let pendingAvail = pendingL.count - pendingReadIdx
        if pendingAvail > 0 {
            let take = min(count, pendingAvail)
            pendingL.withUnsafeBufferPointer { src in
                left.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: src.baseAddress!.advanced(by: pendingReadIdx), count: take)
                }
            }
            pendingR.withUnsafeBufferPointer { src in
                right.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: src.baseAddress!.advanced(by: pendingReadIdx), count: take)
                }
            }
            pendingReadIdx += take
            if pendingReadIdx >= pendingL.count {
                pendingL.removeAll(keepingCapacity: true)
                pendingR.removeAll(keepingCapacity: true)
                pendingReadIdx = 0
            }
            produced += take
        }

        guard produced < count,
              file.framePosition < file.length,
              let converter,
              let inBuf = converterInputBuffer,
              let outBuf = converterOutputBuffer else {
            return (left, right, produced)
        }

        var reachedEOF = false
        while produced < count && !reachedEOF {
            outBuf.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                do {
                    inBuf.frameLength = 0
                    try self.file.read(into: inBuf, frameCount: inBuf.frameCapacity)
                    if inBuf.frameLength == 0 {
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inBuf
                } catch {
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }

            let totalGot = Int(outBuf.frameLength)
            if totalGot > 0, let ch = outBuf.floatChannelData {
                let take = min(totalGot, count - produced)
                left.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.advanced(by: produced).update(from: ch[0], count: take)
                }
                right.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.advanced(by: produced).update(from: ch[1], count: take)
                }
                produced += take

                let leftover = totalGot - take
                if leftover > 0 {
                    pendingL.removeAll(keepingCapacity: true)
                    pendingR.removeAll(keepingCapacity: true)
                    pendingL.append(contentsOf: UnsafeBufferPointer(start: ch[0].advanced(by: take), count: leftover))
                    pendingR.append(contentsOf: UnsafeBufferPointer(start: ch[1].advanced(by: take), count: leftover))
                    pendingReadIdx = 0
                }
            }
            if status == .endOfStream || status == .error || totalGot == 0 {
                reachedEOF = true
            }
        }

        return (left, right, produced)
    }

    /// Convenience random-access read (used for one-shot encoder-delay calibration).
    func readChunk(fromModelFrame modelFrame: Int64, count: Int) -> (left: [Float], right: [Float], validCount: Int) {
        seek(toModelFrame: modelFrame)
        return readSequential(count: count)
    }

    /// Ensures `file.framePosition` actually lands on `targetFrame`, falling back to
    /// sequential discard reads if `AVAudioFile`'s codec seek silently fails or resets to 0.
    private func seekFileAccurately(to targetFrame: Int64) {
        if file.framePosition == targetFrame { return }
        file.framePosition = targetFrame
        let landed = file.framePosition
        if abs(landed - targetFrame) <= 2048 {
            return
        }

        // Codec seek failed or landed far away (common on certain FLAC/MP3 streams):
        // reopen at 0 if we overshot, then fast-forward sequentially in 32k-frame blocks.
        if landed > targetFrame, let reopened = try? AVAudioFile(forReading: fileURL) {
            file = reopened
        }
        guard let scratch = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_768) else {
            return
        }
        while file.framePosition < targetFrame {
            let remaining = targetFrame - file.framePosition
            let want = AVAudioFrameCount(min(remaining, Int64(scratch.frameCapacity)))
            scratch.frameLength = 0
            do {
                try file.read(into: scratch, frameCount: want)
            } catch {
                break
            }
            if scratch.frameLength == 0 { break }
        }
    }
}

private final class StereoRateConverter {
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let ratio: Double
    private var reusableInBuffer: AVAudioPCMBuffer?
    private var reusableOutBuffer: AVAudioPCMBuffer?

    init(from sourceRate: Double, to targetRate: Double) throws {
        guard let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 2, interleaved: false),
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 2, interleaved: false),
              let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            throw VocalSeparationPipeline.PipelineError.failedToCreateConverter
        }
        conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        self.inFormat = inFmt
        self.outFormat = outFmt
        self.converter = conv
        self.ratio = targetRate / sourceRate
    }

    func convert(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
        autoreleasepool {
            let count = min(left.count, right.count)
            guard count > 0 else { return ([], []) }

            let neededIn = AVAudioFrameCount(count)
            if reusableInBuffer == nil || (reusableInBuffer?.frameCapacity ?? 0) < neededIn {
                reusableInBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: neededIn)
            }
            guard let inBuf = reusableInBuffer else { return ([], []) }
            inBuf.frameLength = neededIn
            if let ch = inBuf.floatChannelData {
                left.withUnsafeBufferPointer { ch[0].update(from: $0.baseAddress!, count: count) }
                right.withUnsafeBufferPointer { ch[1].update(from: $0.baseAddress!, count: count) }
            }

            let estOut = AVAudioFrameCount(Int((Double(count) * ratio).rounded(.up)) + 64)
            if reusableOutBuffer == nil || (reusableOutBuffer?.frameCapacity ?? 0) < estOut {
                reusableOutBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: estOut)
            }
            guard let outBuf = reusableOutBuffer else { return ([], []) }
            outBuf.frameLength = 0

            var supplied = false
            var error: NSError?
            _ = converter.convert(to: outBuf, error: &error) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return inBuf
            }

            let got = Int(outBuf.frameLength)
            guard got > 0, let outCh = outBuf.floatChannelData else { return ([], []) }
            let outL = Array(UnsafeBufferPointer(start: outCh[0], count: got))
            let outR = Array(UnsafeBufferPointer(start: outCh[1], count: got))
            return (outL, outR)
        }
    }
}

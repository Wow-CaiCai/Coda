import Accelerate
import Foundation

/// High-precision vDSP STFT / iSTFT processor matching PyTorch `torch.stft` / `torch.istft`
/// (`center=True`, reflect padding, Periodic Hann window, COLA normalization).
/// Uses `vDSP_DFT_zrop` so non-power-of-two UVR-MDX-NET sizes like `n_fft = 6144` (3 * 2048)
/// and `7680` (15 * 512) run natively in Accelerate without zero-padding distortion.
final class VocalSTFTProcessor {
    enum DSPError: LocalizedError {
        case invalidParameters(String)
        case failedToCreateDFTSetup

        var errorDescription: String? {
            switch self {
            case .invalidParameters(let detail): return "DSP 参数无效：\(detail)"
            case .failedToCreateDFTSetup: return "无法初始化 Accelerate DFT 引擎"
            }
        }
    }

    let nFFT: Int
    let hopLength: Int
    let dimF: Int
    let dimT: Int
    let halfN: Int
    let padSize: Int

    private let forwardSetup: OpaquePointer
    private let inverseSetup: OpaquePointer
    private let window: [Float]
    /// Precomputed reciprocal COLA normalization weights (`1 / sum(w^2)`) across `[0 ..< chunkSampleCount]`.
    private let invWinSum: [Float]

    // Reusable scratch buffers (serial inference queue only)
    private var inReal: [Float]
    private var inImag: [Float]
    private var outReal: [Float]
    private var outImag: [Float]
    private var windowedFrame: [Float]
    private var paddedBuffer: [Float]
    private var istftAccumBuffer: [Float]
    private var scaledWindowBuffer: [Float]
    private var lastScaledCompensate: Float = .nan

    init(nFFT: Int, hopLength: Int, dimF: Int, dimT: Int) throws {
        guard nFFT >= 16, nFFT % 2 == 0, hopLength > 0, dimF > 0, dimF <= nFFT / 2 + 1, dimT > 1 else {
            throw DSPError.invalidParameters("nFFT=\(nFFT), hop=\(hopLength), dimF=\(dimF), dimT=\(dimT)")
        }

        guard let fwd = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nFFT), .FORWARD),
              let inv = vDSP_DFT_zrop_CreateSetup(fwd, vDSP_Length(nFFT), .INVERSE) else {
            throw DSPError.failedToCreateDFTSetup
        }

        self.nFFT = nFFT
        self.hopLength = hopLength
        self.dimF = dimF
        self.dimT = dimT
        self.halfN = nFFT / 2
        self.padSize = nFFT / 2
        self.forwardSetup = fwd
        self.inverseSetup = inv

        // Periodic Hann window: w[n] = 0.5 * (1 - cos(2*pi*n / nFFT))
        var w = [Float](repeating: 0, count: nFFT)
        let twoPiOverN = 2.0 * Double.pi / Double(nFFT)
        for n in 0..<nFFT {
            w[n] = Float(0.5 * (1.0 - cos(twoPiOverN * Double(n))))
        }
        self.window = w

        let targetLength = (dimT - 1) * hopLength
        let paddedLength = targetLength + 2 * (nFFT / 2)

        // Precompute constant COLA denominator once for this geometry
        var winSq = [Float](repeating: 0, count: nFFT)
        vDSP_vsq(w, 1, &winSq, 1, vDSP_Length(nFFT))
        var winSum = [Float](repeating: 0, count: paddedLength)
        winSum.withUnsafeMutableBufferPointer { wsBuf in
            let wsBase = wsBuf.baseAddress!
            for t in 0..<dimT {
                let frameStart = t * hopLength
                vDSP_vadd(wsBase.advanced(by: frameStart), 1, winSq, 1, wsBase.advanced(by: frameStart), 1, vDSP_Length(nFFT))
            }
        }
        var invSum = [Float](repeating: 1.0, count: targetLength)
        let pSize = nFFT / 2
        for i in 0..<targetLength {
            let denom = winSum[i + pSize]
            invSum[i] = denom > 1e-8 ? (1.0 / denom) : 1.0
        }
        self.invWinSum = invSum

        self.inReal = [Float](repeating: 0, count: halfN)
        self.inImag = [Float](repeating: 0, count: halfN)
        self.outReal = [Float](repeating: 0, count: halfN)
        self.outImag = [Float](repeating: 0, count: halfN)
        self.windowedFrame = [Float](repeating: 0, count: nFFT)
        self.paddedBuffer = [Float](repeating: 0, count: paddedLength)
        self.istftAccumBuffer = [Float](repeating: 0, count: paddedLength)
        self.scaledWindowBuffer = [Float](repeating: 0, count: nFFT)
    }

    deinit {
        vDSP_DFT_DestroySetup(inverseSetup)
        vDSP_DFT_DestroySetup(forwardSetup)
    }

    /// Number of time-domain samples per fixed-shape chunk: `(dimT - 1) * hopLength`.
    var chunkSampleCount: Int {
        (dimT - 1) * hopLength
    }

    /// Computes stereo STFT into a contiguous `[1, 4, dimF, dimT]` Float32 tensor
    /// with channel order `[L_re, L_im, R_re, R_im]`.
    func stftStereo(
        left: UnsafeBufferPointer<Float>,
        right: UnsafeBufferPointer<Float>,
        into destination: UnsafeMutablePointer<Float>,
        keepNyquist: inout (left: [Float], right: [Float])?
    ) {
        let count = chunkSampleCount
        let planeStride = dimF * dimT
        let lRe = destination
        let lIm = destination.advanced(by: planeStride)
        let rRe = destination.advanced(by: planeStride * 2)
        let rIm = destination.advanced(by: planeStride * 3)

        var nyqL: [Float]? = keepNyquist != nil ? [Float](repeating: 0, count: dimT) : nil
        var nyqR: [Float]? = keepNyquist != nil ? [Float](repeating: 0, count: dimT) : nil

        fillReflectPadded(left, targetLength: count)
        forwardChannelFromPaddedBuffer(realOut: lRe, imagOut: lIm, nyquistOut: &nyqL)

        fillReflectPadded(right, targetLength: count)
        forwardChannelFromPaddedBuffer(realOut: rRe, imagOut: rIm, nyquistOut: &nyqR)

        if let nl = nyqL, let nr = nyqR {
            keepNyquist = (nl, nr)
        }
    }

    /// Convenience wrapper for Swift arrays.
    func stftStereo(left: [Float], right: [Float]) -> [Float] {
        var tensor = [Float](repeating: 0, count: 4 * dimF * dimT)
        var nyq: (left: [Float], right: [Float])? = nil
        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                tensor.withUnsafeMutableBufferPointer { dst in
                    stftStereo(left: lBuf, right: rBuf, into: dst.baseAddress!, keepNyquist: &nyq)
                }
            }
        }
        return tensor
    }

    /// Computes stereo iSTFT from a `[1, 4, dimF, dimT]` tensor `[L_re, L_im, R_re, R_im]`,
    /// zero-padding frequencies above `dimF` up to `nFFT/2 + 1` and applying COLA normalization.
    func istftStereo(
        from source: UnsafePointer<Float>,
        nyquist: (left: [Float], right: [Float])? = nil,
        compensate: Float = 1.0
    ) -> (left: [Float], right: [Float]) {
        let planeStride = dimF * dimT
        let lRe = source
        let lIm = source.advanced(by: planeStride)
        let rRe = source.advanced(by: planeStride * 2)
        let rIm = source.advanced(by: planeStride * 3)

        let left = inverseChannel(realIn: lRe, imagIn: lIm, nyquist: nyquist?.left, compensate: compensate)
        let right = inverseChannel(realIn: rRe, imagIn: rIm, nyquist: nyquist?.right, compensate: compensate)
        return (left, right)
    }

    /// Convenience wrapper for Swift array tensor.
    func istftStereo(from tensor: [Float], compensate: Float = 1.0) -> (left: [Float], right: [Float]) {
        tensor.withUnsafeBufferPointer { src in
            istftStereo(from: src.baseAddress!, nyquist: nil, compensate: compensate)
        }
    }

    // MARK: - Single-Channel Vectorized Forward / Inverse

    private func forwardChannelFromPaddedBuffer(
        realOut: UnsafeMutablePointer<Float>,
        imagOut: UnsafeMutablePointer<Float>,
        nyquistOut: inout [Float]?
    ) {
        var halfScale: Float = 0.5 // vDSP_DFT_zrop forward has a 2x scale factor
        let maxRegularBin = min(dimF, halfN)
        let regularBinCount = max(0, maxRegularBin - 1)
        let strideT = vDSP_Stride(dimT)

        paddedBuffer.withUnsafeBufferPointer { padBuf in
            guard let padBase = padBuf.baseAddress else { return }
            inReal.withUnsafeMutableBufferPointer { inR in
                inImag.withUnsafeMutableBufferPointer { inI in
                    outReal.withUnsafeMutableBufferPointer { outR in
                        outImag.withUnsafeMutableBufferPointer { outI in
                            var splitIn = DSPSplitComplex(realp: inR.baseAddress!, imagp: inI.baseAddress!)

                            for t in 0..<dimT {
                                let frameStart = t * hopLength
                                // Apply periodic Hann window
                                vDSP_vmul(
                                    padBase.advanced(by: frameStart), 1,
                                    window, 1,
                                    &windowedFrame, 1,
                                    vDSP_Length(nFFT)
                                )

                                // SIMD de-interleave even/odd samples into split real/imag for zrop DFT
                                windowedFrame.withUnsafeBytes { raw in
                                    let complexPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                                    vDSP_ctoz(complexPtr, 2, &splitIn, 1, vDSP_Length(halfN))
                                }

                                vDSP_DFT_Execute(
                                    forwardSetup,
                                    inR.baseAddress!, inI.baseAddress!,
                                    outR.baseAddress!, outI.baseAddress!
                                )

                                // Bin 0 (DC): real = outReal[0] * 0.5, imag = 0
                                realOut[t] = outR[0] * halfScale
                                imagOut[t] = 0

                                // Vectorized scale-by-0.5 + strided scatter into [dimF, dimT]
                                if regularBinCount > 0 {
                                    vDSP_vsmul(
                                        outR.baseAddress!.advanced(by: 1), 1,
                                        &halfScale,
                                        realOut.advanced(by: dimT + t), strideT,
                                        vDSP_Length(regularBinCount)
                                    )
                                    vDSP_vsmul(
                                        outI.baseAddress!.advanced(by: 1), 1,
                                        &halfScale,
                                        imagOut.advanced(by: dimT + t), strideT,
                                        vDSP_Length(regularBinCount)
                                    )
                                }

                                // Nyquist bin (f == halfN) is packed in outImag[0]
                                let nyqVal = outI[0] * halfScale
                                if dimF > halfN {
                                    let offset = halfN * dimT + t
                                    realOut[offset] = nyqVal
                                    imagOut[offset] = 0
                                }
                                if nyquistOut != nil {
                                    nyquistOut?[t] = nyqVal
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func inverseChannel(
        realIn: UnsafePointer<Float>,
        imagIn: UnsafePointer<Float>,
        nyquist: [Float]?,
        compensate: Float
    ) -> [Float] {
        let targetLength = chunkSampleCount
        let paddedLength = targetLength + 2 * padSize
        vDSP_vclr(&istftAccumBuffer, 1, vDSP_Length(paddedLength))

        // Cache scaled synthesis window (`window * compensate / nFFT`) across chunks
        if compensate != lastScaledCompensate {
            var invScale = compensate / Float(nFFT)
            vDSP_vsmul(window, 1, &invScale, &scaledWindowBuffer, 1, vDSP_Length(nFFT))
            lastScaledCompensate = compensate
        }

        let maxRegularBin = min(dimF, halfN)
        let regularBinCount = max(0, maxRegularBin - 1)
        let tailZeroCount = max(0, halfN - maxRegularBin)
        let strideT = vDSP_Stride(dimT)
        var unityScale: Float = 1.0

        // Clear high-frequency bins above dimF once (they remain 0 across all dimT frames)
        if tailZeroCount > 0 {
            inReal.withUnsafeMutableBufferPointer { inR in
                vDSP_vclr(inR.baseAddress!.advanced(by: maxRegularBin), 1, vDSP_Length(tailZeroCount))
            }
            inImag.withUnsafeMutableBufferPointer { inI in
                vDSP_vclr(inI.baseAddress!.advanced(by: maxRegularBin), 1, vDSP_Length(tailZeroCount))
            }
        }

        inReal.withUnsafeMutableBufferPointer { inR in
            inImag.withUnsafeMutableBufferPointer { inI in
                outReal.withUnsafeMutableBufferPointer { outR in
                    outImag.withUnsafeMutableBufferPointer { outI in
                        istftAccumBuffer.withUnsafeMutableBufferPointer { accumBuf in
                            let accumBase = accumBuf.baseAddress!
                            var splitOut = DSPSplitComplex(realp: outR.baseAddress!, imagp: outI.baseAddress!)

                            for t in 0..<dimT {
                                // Pack DC (inReal[0]) and Nyquist (inImag[0])
                                inR[0] = realIn[t]
                                if dimF > halfN {
                                    inI[0] = realIn[halfN * dimT + t]
                                } else if let nyquist {
                                    inI[0] = nyquist[t]
                                } else {
                                    inI[0] = 0
                                }

                                // Vectorized strided gather from [dimF, dimT]
                                if regularBinCount > 0 {
                                    vDSP_vsmul(
                                        realIn.advanced(by: dimT + t), strideT,
                                        &unityScale,
                                        inR.baseAddress!.advanced(by: 1), 1,
                                        vDSP_Length(regularBinCount)
                                    )
                                    vDSP_vsmul(
                                        imagIn.advanced(by: dimT + t), strideT,
                                        &unityScale,
                                        inI.baseAddress!.advanced(by: 1), 1,
                                        vDSP_Length(regularBinCount)
                                    )
                                }

                                vDSP_DFT_Execute(
                                    inverseSetup,
                                    inR.baseAddress!, inI.baseAddress!,
                                    outR.baseAddress!, outI.baseAddress!
                                )

                                // SIMD re-interleave split real/imag into contiguous time-domain frame
                                windowedFrame.withUnsafeMutableBytes { raw in
                                    let complexPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                                    vDSP_ztoc(&splitOut, 1, complexPtr, 2, vDSP_Length(halfN))
                                }

                                // Vectorized multiply-add: accum += synthFrame * scaledWindow
                                let frameStart = t * hopLength
                                vDSP_vma(
                                    windowedFrame, 1,
                                    scaledWindowBuffer, 1,
                                    accumBase.advanced(by: frameStart), 1,
                                    accumBase.advanced(by: frameStart), 1,
                                    vDSP_Length(nFFT)
                                )
                            }
                        }
                    }
                }
            }
        }

        // Vectorized COLA normalization and center crop
        var result = [Float](repeating: 0, count: targetLength)
        istftAccumBuffer.withUnsafeBufferPointer { accumBuf in
            vDSP_vmul(
                accumBuf.baseAddress!.advanced(by: padSize), 1,
                invWinSum, 1,
                &result, 1,
                vDSP_Length(targetLength)
            )
        }
        return result
    }

    private func fillReflectPadded(_ input: UnsafeBufferPointer<Float>, targetLength: Int) {
        let paddedLength = targetLength + 2 * padSize
        let n = min(input.count, targetLength)
        vDSP_vclr(&paddedBuffer, 1, vDSP_Length(paddedLength))
        guard n > 0, let base = input.baseAddress else { return }

        paddedBuffer.withUnsafeMutableBufferPointer { dst in
            let dstBase = dst.baseAddress!
            dstBase.advanced(by: padSize).update(from: base, count: n)

            // Left & right reflect padding matching torch.nn.functional.pad(..., mode='reflect')
            if targetLength > 1 {
                for i in 0..<padSize {
                    let src = reflectIndex(padSize - i, length: targetLength)
                    dstBase[i] = dstBase[padSize + src]
                }
                for i in 0..<padSize {
                    let src = reflectIndex(targetLength - 2 - i, length: targetLength)
                    dstBase[padSize + targetLength + i] = dstBase[padSize + src]
                }
            }
        }
    }

    private func reflectIndex(_ raw: Int, length: Int) -> Int {
        guard length > 1 else { return 0 }
        let period = 2 * (length - 1)
        var idx = raw % period
        if idx < 0 { idx += period }
        return idx < length ? idx : (period - idx)
    }
}

/// Chunk-level overlap-adder that discards STFT boundary reflection artifacts (~10% per edge)
/// and applies precomputed raised-cosine crossfade strictly across the valid interior overlap zone.
struct ChunkOverlapAdder {
    let chunkSize: Int
    let hopSize: Int
    let trimSamples: Int
    let crossfadeSamples: Int

    private let fadeInWeights: [Float]
    private let fadeOutWeights: [Float]
    private var tailL: [Float] = []
    private var tailR: [Float] = []
    private var hasPrevious = false

    /// Initializes a 50%-overlap chunk combiner.
    /// - Parameters:
    ///   - chunkSize: Full chunk sample count (e.g. `(dimT - 1) * hopLength` ≈ 261120).
    ///   - trimRatio: Fraction discarded from each chunk edge (default `0.10`).
    init(chunkSize: Int, trimRatio: Double = 0.10) {
        self.chunkSize = chunkSize
        self.hopSize = chunkSize / 2
        // Valid region of each chunk is [trim ..< chunkSize - trim].
        // Overlap between consecutive valid regions = (chunkSize - 2*trim) - hopSize.
        let maxTrim = max(0, (chunkSize - hopSize) / 2 - 256)
        self.trimSamples = min(Int((Double(chunkSize) * trimRatio).rounded()), maxTrim)
        let fadeLen = max(0, (chunkSize - 2 * trimSamples) - hopSize)
        self.crossfadeSamples = fadeLen

        if fadeLen > 0 {
            var wIn = [Float](repeating: 0, count: fadeLen)
            var wOut = [Float](repeating: 0, count: fadeLen)
            let denom = Float(max(fadeLen - 1, 1))
            for i in 0..<fadeLen {
                let v = 0.5 * (1.0 - cosf(Float.pi * Float(i) / denom))
                wIn[i] = v
                wOut[i] = 1.0 - v
            }
            self.fadeInWeights = wIn
            self.fadeOutWeights = wOut
        } else {
            self.fadeInWeights = []
            self.fadeOutWeights = []
        }
    }

    mutating func reset() {
        tailL.removeAll(keepingCapacity: true)
        tailR.removeAll(keepingCapacity: true)
        hasPrevious = false
    }

    /// Consumes a separated chunk `[0 ..< chunkSize]` and returns the newly finalized,
    /// zero-offset stereo output slice.
    mutating func push(
        left: [Float],
        right: [Float],
        isFirstChunk: Bool,
        isLastChunk: Bool,
        validInputSamples: Int
    ) -> (left: [Float], right: [Float]) {
        let validEnd = chunkSize - trimSamples
        let fadeLen = crossfadeSamples

        if isFirstChunk || !hasPrevious {
            let emitEnd: Int
            if isLastChunk {
                emitEnd = min(validInputSamples, chunkSize)
            } else {
                emitEnd = max(0, validEnd - fadeLen)
            }
            let outL = Array(left[0..<emitEnd])
            let outR = Array(right[0..<emitEnd])

            if !isLastChunk && fadeLen > 0 {
                tailL = Array(left[emitEnd..<validEnd])
                tailR = Array(right[emitEnd..<validEnd])
                hasPrevious = true
            } else {
                hasPrevious = false
            }
            return (outL, outR)
        }

        // Subsequent chunk: its valid region starts at `trimSamples`, which aligns
        // sample-for-sample with the start of `tailL/tailR` from the previous chunk.
        let overlapCount = min(fadeLen, tailL.count, max(0, chunkSize - trimSamples))
        let bodyStart = trimSamples + overlapCount
        let bodyEnd: Int
        if isLastChunk {
            bodyEnd = min(validInputSamples, chunkSize)
        } else {
            bodyEnd = max(bodyStart, validEnd - fadeLen)
        }

        let bodyCount = max(0, bodyEnd - bodyStart)
        let totalEmit = overlapCount + bodyCount
        var outL = [Float](repeating: 0, count: totalEmit)
        var outR = [Float](repeating: 0, count: totalEmit)

        // Vectorized raised-cosine crossfade across valid interior overlap zone
        if overlapCount > 0 {
            let n = vDSP_Length(overlapCount)
            left.withUnsafeBufferPointer { lBuf in
                right.withUnsafeBufferPointer { rBuf in
                    outL.withUnsafeMutableBufferPointer { oL in
                        outR.withUnsafeMutableBufferPointer { oR in
                            vDSP_vmma(
                                tailL, 1,
                                fadeOutWeights, 1,
                                lBuf.baseAddress!.advanced(by: trimSamples), 1,
                                fadeInWeights, 1,
                                oL.baseAddress!, 1,
                                n
                            )
                            vDSP_vmma(
                                tailR, 1,
                                fadeOutWeights, 1,
                                rBuf.baseAddress!.advanced(by: trimSamples), 1,
                                fadeInWeights, 1,
                                oR.baseAddress!, 1,
                                n
                            )
                        }
                    }
                }
            }
        }

        if bodyCount > 0 {
            left.withUnsafeBufferPointer { lBuf in
                outL.withUnsafeMutableBufferPointer { oL in
                    oL.baseAddress!.advanced(by: overlapCount).update(
                        from: lBuf.baseAddress!.advanced(by: bodyStart),
                        count: bodyCount
                    )
                }
            }
            right.withUnsafeBufferPointer { rBuf in
                outR.withUnsafeMutableBufferPointer { oR in
                    oR.baseAddress!.advanced(by: overlapCount).update(
                        from: rBuf.baseAddress!.advanced(by: bodyStart),
                        count: bodyCount
                    )
                }
            }
        }

        if !isLastChunk && fadeLen > 0 {
            let nextTailStart = max(0, validEnd - fadeLen)
            tailL = Array(left[nextTailStart..<validEnd])
            tailR = Array(right[nextTailStart..<validEnd])
            hasPrevious = true
        } else {
            tailL.removeAll(keepingCapacity: true)
            tailR.removeAll(keepingCapacity: true)
            hasPrevious = false
        }

        return (outL, outR)
    }
}

/// Estimates small encoder-delay frame offsets (e.g. MP3/AAC padding frames) between
/// `AudioPlayer`'s bypass PCM and `AVAudioFile`'s decoded PCM using normalized vDSP correlation.
enum DelayAlignmentEstimator {
    /// Returns the integer sample lag `delta` such that `reference[i + delta] ≈ probe[i]`,
    /// searched over `[-maxLag, +maxLag]`, or `0` if correlation confidence is too low (e.g. silence).
    static func estimateLag(
        probe: [Float],
        reference: [Float],
        referenceStartOffset: Int,
        maxLag: Int = 4096
    ) -> Int {
        let probeLen = probe.count
        guard probeLen >= 256, reference.count >= probeLen else { return 0 }

        var probeEnergy: Float = 0
        vDSP_svesq(probe, 1, &probeEnergy, vDSP_Length(probeLen))
        guard probeEnergy > 1e-4 else { return 0 }

        let minStart = max(0, referenceStartOffset - maxLag)
        let maxStart = min(reference.count - probeLen, referenceStartOffset + maxLag)
        guard maxStart >= minStart else { return 0 }

        let searchCount = maxStart - minStart + 1
        var correlations = [Float](repeating: 0, count: searchCount)

        reference.withUnsafeBufferPointer { refBuf in
            probe.withUnsafeBufferPointer { probeBuf in
                vDSP_conv(
                    refBuf.baseAddress!.advanced(by: minStart), 1,
                    probeBuf.baseAddress!, 1,
                    &correlations, 1,
                    vDSP_Length(searchCount),
                    vDSP_Length(probeLen)
                )
            }
        }

        var bestVal: Float = -.greatestFiniteMagnitude
        var bestIdx: vDSP_Length = 0
        vDSP_maxvi(correlations, 1, &bestVal, &bestIdx, vDSP_Length(searchCount))

        let matchedStart = minStart + Int(bestIdx)
        var refEnergy: Float = 0
        reference.withUnsafeBufferPointer { refBuf in
            vDSP_svesq(refBuf.baseAddress!.advanced(by: matchedStart), 1, &refEnergy, vDSP_Length(probeLen))
        }
        let denom = sqrtf(max(probeEnergy * refEnergy, 1e-12))
        let normalizedCorr = bestVal / denom
        guard normalizedCorr > 0.65 else { return 0 }

        return matchedStart - referenceStartOffset
    }
}

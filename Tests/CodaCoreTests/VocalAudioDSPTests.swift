import Accelerate
import Foundation
import Testing
@testable import CodaCore

@Suite struct VocalAudioDSPTests {
    /// Phase 2.5 Gate Test 1:
    /// Skip CoreML and execute `Original -> STFT -> iSTFT -> Reconstructed` across
    /// 10 seconds of stereo audio (using non-power-of-two `n_fft = 6144`, `hop = 1024`,
    /// full Nyquist `dim_f = 3073` and realistic `dim_f = 3072` band-limited signals),
    /// asserting RMS error < -90 dB.
    @Test func stftIstftIdentityReconstructionBelowMinus90dB() throws {
        let sampleRate = 44_100.0
        let nFFT = 6144
        let hopLength = 1024
        let dimT = 256
        let dimF = 3072 // Standard UVR-MDX-NET-Inst_HQ_5 effective frequency bins (< Nyquist)

        let processor = try VocalSTFTProcessor(nFFT: nFFT, hopLength: hopLength, dimF: dimF, dimT: dimT)
        let chunkSamples = processor.chunkSampleCount
        let totalSamples = Int(sampleRate * 10.0) // 10 seconds = 441,000 samples

        // Synthesize 10 seconds of rich stereo multi-tone + chirp audio below Nyquist (20 Hz .. 18 kHz)
        var origL = [Float](repeating: 0, count: totalSamples)
        var origR = [Float](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples {
            let t = Double(i) / sampleRate
            let chirpPhase = 2.0 * Double.pi * (220.0 * t + 400.0 * t * t)
            origL[i] = Float(
                0.35 * sin(2.0 * Double.pi * 440.0 * t)
                + 0.25 * sin(2.0 * Double.pi * 2400.0 * t)
                + 0.20 * sin(chirpPhase)
            )
            origR[i] = Float(
                0.30 * cos(2.0 * Double.pi * 554.37 * t)
                + 0.25 * sin(2.0 * Double.pi * 5200.0 * t)
                + 0.20 * cos(chirpPhase * 0.85)
            )
        }

        // Run through 50%-overlap ChunkOverlapAdder + STFT -> iSTFT across the full 10 seconds
        var adder = ChunkOverlapAdder(chunkSize: chunkSamples, trimRatio: 0.10)
        let hop = chunkSamples / 2
        var reconL: [Float] = []
        var reconR: [Float] = []
        reconL.reserveCapacity(totalSamples)
        reconR.reserveCapacity(totalSamples)

        var cursor = 0
        var isFirst = true
        while cursor < totalSamples {
            let validCount = min(chunkSamples, totalSamples - cursor)
            let isLast = cursor + validCount >= totalSamples
            var sliceL = [Float](repeating: 0, count: chunkSamples)
            var sliceR = [Float](repeating: 0, count: chunkSamples)
            for i in 0..<validCount {
                sliceL[i] = origL[cursor + i]
                sliceR[i] = origR[cursor + i]
            }

            let spec = processor.stftStereo(left: sliceL, right: sliceR)
            let inv = processor.istftStereo(from: spec, compensate: 1.0)
            let combined = adder.push(
                left: inv.left,
                right: inv.right,
                isFirstChunk: isFirst,
                isLastChunk: isLast,
                validInputSamples: validCount
            )
            reconL.append(contentsOf: combined.left)
            reconR.append(contentsOf: combined.right)

            if isLast { break }
            cursor += hop
            isFirst = false
        }

        #expect(reconL.count == totalSamples)
        #expect(reconR.count == totalSamples)

        // Compute RMS error in dB relative to signal RMS (ignoring tiny edge reflection margin of 1024 samples)
        let margin = 1024
        var errSq: Double = 0
        var sigSq: Double = 0
        for i in margin..<(totalSamples - margin) {
            let eL = Double(origL[i] - reconL[i])
            let eR = Double(origR[i] - reconR[i])
            errSq += eL * eL + eR * eR
            sigSq += Double(origL[i]) * Double(origL[i]) + Double(origR[i]) * Double(origR[i])
        }
        let rmsRatio = sqrt(errSq / max(sigSq, 1e-20))
        let errorDB = 20.0 * log10(max(rmsRatio, 1e-12))

        #expect(errorDB < -90.0, "Expected STFT->iSTFT identity RMS error < -90 dB, got \(errorDB) dB")
    }

    @Test func stftIstftSupportsAlternateDimF2560() throws {
        let processor = try VocalSTFTProcessor(nFFT: 6144, hopLength: 1024, dimF: 2560, dimT: 64)
        let n = processor.chunkSampleCount
        let left = (0..<n).map { i in Float(0.5 * sin(2.0 * Double.pi * 1000.0 * Double(i) / 44_100.0)) }
        let right = (0..<n).map { i in Float(0.5 * cos(2.0 * Double.pi * 1500.0 * Double(i) / 44_100.0)) }

        let spec = processor.stftStereo(left: left, right: right)
        let out = processor.istftStereo(from: spec, compensate: 1.0)

        #expect(out.left.count == n)
        var errSq: Double = 0
        var sigSq: Double = 0
        for i in 1024..<(n - 1024) {
            let dL = Double(left[i] - out.left[i])
            let dR = Double(right[i] - out.right[i])
            errSq += dL * dL + dR * dR
            sigSq += Double(left[i] * left[i] + right[i] * right[i])
        }
        let errorDB = 20.0 * log10(max(sqrt(errSq / max(sigSq, 1e-20)), 1e-12))
        #expect(errorDB < -90.0, "Expected dimF=2560 identity RMS error < -90 dB, got \(errorDB) dB")
    }

    @Test func delayAlignmentEstimatorRecoversExactEncoderOffset() {
        let refLen = 16_384
        var rngState: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextRand() -> Float {
            rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
            let bits = Float((rngState >> 33) & 0xFFFF) / 32768.0 - 1.0
            return bits
        }
        let reference = (0..<refLen).map { _ in nextRand() }

        let baseOffset = 5000
        let trueLag = 1152 // Typical MP3 encoder delay
        let probeLen = 2048
        let probe = Array(reference[(baseOffset + trueLag)..<(baseOffset + trueLag + probeLen)])

        let estimated = DelayAlignmentEstimator.estimateLag(
            probe: probe,
            reference: reference,
            referenceStartOffset: baseOffset,
            maxLag: 4096
        )
        #expect(estimated == trueLag)
    }

    @Test func singModeGainCurveMatchesSpec() {
        // 0% -> -26 dB (~0.0501187)
        let minGain = SingModeController.linearGain(forSliderValue: 0.0)
        #expect(abs(minGain - 0.0501187) < 0.001)

        // 100% -> 0 dB (exact 1.0 lossless bypass)
        let maxGain = SingModeController.linearGain(forSliderValue: 1.0)
        #expect(maxGain == 1.0)

        // Monotonic increase
        let midGain = SingModeController.linearGain(forSliderValue: 0.5)
        #expect(midGain > minGain && midGain < maxGain)
    }

    @Test func stemCacheWriteStatusAndShortEOFCompletion() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("coda-stem-cache-test-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let fakeSource = tempDir.appendingPathComponent("track.mp3")
        try Data(repeating: 0x55, count: 1024).write(to: fakeSource)

        let nominalTotal: Int64 = 10_000
        let actualEOF: Int64 = 9_500
        let cache = try #require(VocalStemCache(
            sourceURL: fakeSource,
            modelVersion: "test-v1",
            sampleRate: 44_100,
            totalFrames: nominalTotal,
            directory: tempDir
        ))

        // Write [0 ..< actualEOF] (shorter than nominalTotal, as happens on MP3/AAC/resampled files).
        let zeros = [Float](repeating: 0.1, count: Int(actualEOF))
        #expect(cache.write(left: zeros, right: zeros, atFrame: 0) == true)
        #expect(cache.isCompleted == false)
        #expect(cache.firstMissingRange(upTo: nominalTotal) == actualEOF..<nominalTotal)
        #expect(cache.firstMissingRange(upTo: actualEOF) == nil)

        // Marking completed at actualEOF persists and reopens as completed.
        cache.markCompleted(totalWrittenFrames: actualEOF)
        #expect(cache.isCompleted == true)
        cache.close()

        // Writing to a closed handle returns false so precompute loops never spin on I/O failure.
        #expect(cache.write(left: [0.0], right: [0.0], atFrame: 0) == false)

        #expect(VocalStemCache.hasCompletedCache(
            for: fakeSource,
            modelVersion: "test-v1",
            sampleRate: 44_100,
            directory: tempDir
        ) == true)

        let reopened = try #require(VocalStemCache(
            sourceURL: fakeSource,
            modelVersion: "test-v1",
            sampleRate: 44_100,
            totalFrames: nominalTotal,
            directory: tempDir
        ))
        #expect(reopened.isCompleted == true)
        #expect(reopened.writtenFrames == actualEOF)
        reopened.close()
    }
}

import CVocalRingBuffer
import Foundation
import Testing
@testable import CodaCore

@Suite struct VocalRingBufferTests {
    @Test func losslessBypassAtFullGainAndSmoothVocalAttenuation() {
        let sr = 44_100.0
        guard let rb = vocal_ring_buffer_create(UInt32(sr * 2), sr) else {
            Issue.record("Failed to create VocalRingBuffer")
            return
        }
        defer { vocal_ring_buffer_destroy(rb) }

        let gen = vocal_ring_buffer_generation(rb)
        let frames = 4096
        let instL = [Float](repeating: 0.25, count: frames)
        let instR = [Float](repeating: -0.25, count: frames)
        let vocL = [Float](repeating: 0.50, count: frames)
        let vocR = [Float](repeating: 0.50, count: frames)

        let written = vocal_ring_buffer_write(rb, instL, instR, vocL, vocR, UInt32(frames), 0, gen)
        #expect(written == UInt32(frames))

        // At 100% vocal gain (1.0), C mixer returns lossless original bypass untouched.
        vocal_ring_buffer_set_target_vocal_gain(rb, 1.0)
        vocal_ring_buffer_arm(rb, 0)

        var bypassPCM = [Float](repeating: 0.75, count: frames * 2)
        let activeAtFull = bypassPCM.withUnsafeMutableBufferPointer { buf in
            vocal_ring_buffer_process_interleaved(rb, buf.baseAddress!, 512, 2, 0)
        }
        #expect(activeAtFull == false)
        #expect(bypassPCM[0] == 0.75)

        // Now lower vocal gain to 0.0 and process past the 50ms crossfade-in (~2205 frames).
        vocal_ring_buffer_set_target_vocal_gain(rb, 0.0)
        var mixPCM = [Float](repeating: 0.75, count: frames * 2)
        let active = mixPCM.withUnsafeMutableBufferPointer { buf in
            vocal_ring_buffer_process_interleaved(rb, buf.baseAddress!, UInt32(frames), 2, 0)
        }
        #expect(active == true)

        // By the end of 4096 frames (~93ms), wetMix == 1.0 and smoothed gain -> ~0, so output -> inst (0.25, -0.25)
        let lastL = mixPCM[(frames - 1) * 2]
        let lastR = mixPCM[(frames - 1) * 2 + 1]
        #expect(abs(lastL - 0.25) < 0.01)
        #expect(abs(lastR - (-0.25)) < 0.01)
    }

    @Test func underrunFadesBackToBypassWithoutSilence() {
        let sr = 44_100.0
        guard let rb = vocal_ring_buffer_create(UInt32(sr * 2), sr) else {
            Issue.record("Failed to create VocalRingBuffer")
            return
        }
        defer { vocal_ring_buffer_destroy(rb) }

        let gen = vocal_ring_buffer_generation(rb)
        let supplyFrames = 3000 // Enough to finish 50ms crossfade-in (2205 frames), then starve
        let instL = [Float](repeating: 0.1, count: supplyFrames)
        let instR = [Float](repeating: 0.1, count: supplyFrames)
        let vocL = [Float](repeating: 0.0, count: supplyFrames)
        let vocR = [Float](repeating: 0.0, count: supplyFrames)

        _ = vocal_ring_buffer_write(rb, instL, instR, vocL, vocR, UInt32(supplyFrames), 0, gen)
        vocal_ring_buffer_set_target_vocal_gain(rb, 0.0)
        vocal_ring_buffer_arm(rb, 0)

        var firstSlice = [Float](repeating: 0.8, count: supplyFrames * 2)
        _ = firstSlice.withUnsafeMutableBufferPointer {
            vocal_ring_buffer_process_interleaved(rb, $0.baseAddress!, UInt32(supplyFrames), 2, 0)
        }
        #expect(vocal_ring_buffer_state(rb) == VOCAL_MIXER_ACTIVE)

        // Next 2048 frames have no separated data -> must gracefully fade over 20ms back to bypass 0.8 (never 0.0 silence!)
        let dryFrames = 2048
        var drySlice = [Float](repeating: 0.8, count: dryFrames * 2)
        _ = drySlice.withUnsafeMutableBufferPointer {
            vocal_ring_buffer_process_interleaved(rb, $0.baseAddress!, UInt32(dryFrames), 2, Int64(supplyFrames))
        }

        #expect(vocal_ring_buffer_state(rb) == VOCAL_MIXER_UNDERRUN_FALLBACK)
        #expect(vocal_ring_buffer_take_underrun_flag(rb) == true)
        // Final sample must be full bypass 0.8, and no sample along the transition dropped to silence
        #expect(abs(drySlice[(dryFrames - 1) * 2] - 0.8) < 0.001)
        let minSample = drySlice.min() ?? 0
        #expect(minSample > 0.05, "Underrun fallback must never drop to silence, saw \(minSample)")
    }

    @Test func seekResetRejectsStaleGenerationAndAppliesFadeIn() {
        let sr = 44_100.0
        guard let rb = vocal_ring_buffer_create(UInt32(sr), sr) else {
            Issue.record("Failed to create VocalRingBuffer")
            return
        }
        defer { vocal_ring_buffer_destroy(rb) }

        let oldGen = vocal_ring_buffer_generation(rb)
        let newGen = vocal_ring_buffer_reset(rb, true)
        #expect(newGen == oldGen + 1)

        // Stale producer write with oldGen must be rejected immediately
        let zeros = [Float](repeating: 0.5, count: 256)
        let staleWritten = vocal_ring_buffer_write(rb, zeros, zeros, zeros, zeros, 256, 0, oldGen)
        #expect(staleWritten == 0)

        // First sample after seek reset must start at 0.0 (512-sample Fade-In) and reach full amplitude by frame 512
        var pcm = [Float](repeating: 1.0, count: 1024 * 2)
        _ = pcm.withUnsafeMutableBufferPointer {
            vocal_ring_buffer_process_interleaved(rb, $0.baseAddress!, 1024, 2, 10_000)
        }
        #expect(abs(pcm[0]) < 0.01)
        #expect(abs(pcm[512 * 2] - 1.0) < 0.01)
    }

    @Test func bypassSnapshotCapturesAlignedMonoFrames() {
        let sr = 44_100.0
        guard let rb = vocal_ring_buffer_create(UInt32(sr), sr) else {
            Issue.record("Failed to create VocalRingBuffer")
            return
        }
        defer { vocal_ring_buffer_destroy(rb) }

        vocal_ring_buffer_request_bypass_snapshot(rb, 512)
        var pcm = [Float](repeating: 0, count: 512 * 2)
        for i in 0..<512 {
            pcm[i * 2] = Float(i) / 512.0
            pcm[i * 2 + 1] = Float(i) / 512.0
        }
        _ = pcm.withUnsafeMutableBufferPointer {
            vocal_ring_buffer_process_interleaved(rb, $0.baseAddress!, 512, 2, 12_345)
        }

        var mono = [Float](repeating: 0, count: 512)
        var startFrame: Int64 = 0
        let count = mono.withUnsafeMutableBufferPointer {
            vocal_ring_buffer_read_bypass_snapshot(rb, $0.baseAddress!, 512, &startFrame)
        }
        #expect(count == 512)
        #expect(startFrame == 12_345)
        #expect(abs(mono[100] - Float(100) / 512.0) < 1e-6)
    }
}

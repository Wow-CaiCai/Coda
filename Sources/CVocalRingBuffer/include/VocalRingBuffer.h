#ifndef VOCAL_RING_BUFFER_H
#define VOCAL_RING_BUFFER_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum VocalMixerState {
    VOCAL_MIXER_BYPASS = 0,
    VOCAL_MIXER_ARMED = 1,
    VOCAL_MIXER_FADING_IN = 2,
    VOCAL_MIXER_ACTIVE = 3,
    VOCAL_MIXER_UNDERRUN_FALLBACK = 4,
    VOCAL_MIXER_FADING_OUT = 5
} VocalMixerState;

typedef struct VocalRingBuffer VocalRingBuffer;
typedef struct VocalRenderSlot VocalRenderSlot;

/// Creates a lock-free C11 atomic slot bridging `AudioPlayerRenderProcessor`
/// and an optional `VocalRingBuffer` with zero locks on the real-time audio thread.
VocalRenderSlot * _Nullable vocal_render_slot_create(void);
void vocal_render_slot_destroy(VocalRenderSlot * _Nullable slot);
void vocal_render_slot_set_buffer(VocalRenderSlot * _Nonnull slot, VocalRingBuffer * _Nullable rb);
bool vocal_render_slot_is_actively_rendering(const VocalRenderSlot * _Nonnull slot);
/// Blocks the calling background reclamation thread until all in-flight audio render
/// callbacks that could still observe a previously detached `VocalRingBuffer` have exited.
/// Must NEVER be called from the real-time audio thread or the main thread.
void vocal_render_wait_quiescent(void);
bool vocal_render_slot_process_interleaved(
    VocalRenderSlot * _Nonnull slot,
    float * _Nonnull interleavedBypassPCM,
    uint32_t frameCount,
    uint32_t channelCount,
    int64_t streamStartFrame
);

/// Allocates a lock-free SPSC stereo ring buffer holding `capacityFrames` frames
/// of dual-stem audio (`inst` + `vocals`) for the given output sample rate.
VocalRingBuffer * _Nullable vocal_ring_buffer_create(uint32_t capacityFrames, double sampleRate);

/// Destroys the ring buffer and frees all memory. Must only be called after the
/// audio render thread has stopped referencing this pointer.
void vocal_ring_buffer_destroy(VocalRingBuffer * _Nullable rb);

/// Resets buffer contents, increments generationID, and prepares a seek fade-in
/// when `applyFadeIn` is true. Safe to call from producer/control threads while
/// the render thread is running (transitions safely via atomics).
uint64_t vocal_ring_buffer_reset(VocalRingBuffer * _Nonnull rb, bool applyFadeIn);

/// Returns the current generation ID.
uint64_t vocal_ring_buffer_generation(const VocalRingBuffer * _Nonnull rb);

/// Configures the target vocal gain in linear scale (0.0501 ~ 1.0).
/// Smoothed per-sample in the audio render thread with a one-pole filter.
void vocal_ring_buffer_set_target_vocal_gain(VocalRingBuffer * _Nonnull rb, float gain);

/// Reads the current target vocal gain.
float vocal_ring_buffer_get_target_vocal_gain(const VocalRingBuffer * _Nonnull rb);

/// Enables or disables separation mixing. Disabling triggers a smooth fade-out
/// back to bypass audio.
void vocal_ring_buffer_set_enabled(VocalRingBuffer * _Nonnull rb, bool enabled);

/// Suppresses original-vocal bypass leak while seeking in Sing mode until the
/// first post-seek separated frames arrive (capped internally at 1.5s as a safety valve).
void vocal_ring_buffer_set_seek_mute(VocalRingBuffer * _Nonnull rb, bool muted);

/// Arms cold-start crossfade-in at `armStartFrame` (in AudioPlayer's output
/// stream frame coordinates). If `armStartFrame < 0`, crossfade starts as soon
/// as matching frames are available.
void vocal_ring_buffer_arm(VocalRingBuffer * _Nonnull rb, int64_t armStartFrame);

/// Sets the minimum buffered frames required before recovering from underrun.
void vocal_ring_buffer_set_underrun_recovery_frames(VocalRingBuffer * _Nonnull rb, uint32_t frames);

/// Returns how many frames are currently available to read.
uint32_t vocal_ring_buffer_available_read(const VocalRingBuffer * _Nonnull rb);

/// Returns how many frames of free space are available to write.
uint32_t vocal_ring_buffer_available_write(const VocalRingBuffer * _Nonnull rb);

/// Returns the stream frame index of the next frame to be read (or -1 if empty).
int64_t vocal_ring_buffer_read_frame_index(const VocalRingBuffer * _Nonnull rb);

/// Returns the stream frame index of the last consumed/rendered frame.
int64_t vocal_ring_buffer_consumed_frame_index(const VocalRingBuffer * _Nonnull rb);

/// Returns the current mixer state (atomic snapshot).
VocalMixerState vocal_ring_buffer_state(const VocalRingBuffer * _Nonnull rb);

/// Returns true if an underrun occurred since the last check (and clears the flag).
bool vocal_ring_buffer_take_underrun_flag(VocalRingBuffer * _Nonnull rb);

/// Producer-only: writes `frameCount` stereo frames of separated `inst` and `vocals`
/// starting at `startFrame` (in AudioPlayer stream frame coordinates), tagged with
/// `expectedGeneration`. Returns the number of frames actually written (0 if
/// generation is stale or buffer is full).
uint32_t vocal_ring_buffer_write(
    VocalRingBuffer * _Nonnull rb,
    const float * _Nonnull instL,
    const float * _Nonnull instR,
    const float * _Nonnull vocalL,
    const float * _Nonnull vocalR,
    uint32_t frameCount,
    int64_t startFrame,
    uint64_t expectedGeneration
);

/// Requests the audio render thread to capture a mono bypass PCM snapshot
/// (up to `maxFrames`, capped internally to 4096) for encoder-delay alignment.
void vocal_ring_buffer_request_bypass_snapshot(VocalRingBuffer * _Nonnull rb, uint32_t maxFrames);

/// Checks if the bypass snapshot is ready. If ready, copies up to `outCapacity`
/// mono samples into `outMono`, writes the starting stream frame into `outStartFrame`,
/// and returns the number of samples copied; otherwise returns 0.
uint32_t vocal_ring_buffer_read_bypass_snapshot(
    VocalRingBuffer * _Nonnull rb,
    float * _Nonnull outMono,
    uint32_t outCapacity,
    int64_t * _Nonnull outStartFrame
);

/// Real-time audio thread ONLY (lock-free, allocation-free, ARC-free).
/// Mixes separated `Inst + Vocals * smoothedGain` into `interleavedBypassPCM` in place,
/// synchronized to `streamStartFrame`.
/// Handles 50ms cold-start crossfade, 20ms underrun fallback to bypass, 512-sample
/// seek fade-in, and 100% lossless bypass when vocal gain >= 0.9995 or disabled.
/// Returns true if separated audio is actively being blended/rendered.
bool vocal_ring_buffer_process_interleaved(
    VocalRingBuffer * _Nonnull rb,
    float * _Nonnull interleavedBypassPCM,
    uint32_t frameCount,
    uint32_t channelCount,
    int64_t streamStartFrame
);

#ifdef __cplusplus
}
#endif

#endif // VOCAL_RING_BUFFER_H

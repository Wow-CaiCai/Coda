#include "VocalRingBuffer.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define VOCAL_RB_SNAPSHOT_CAP 4096u
#define VOCAL_RB_SEEK_FADE_IN_FRAMES 1024u
#define VOCAL_RB_GAIN_SMOOTH_ALPHA 0.005f

struct VocalRingBuffer {
    uint32_t capacity;
    double sampleRate;

    float *instL;
    float *instR;
    float *vocalL;
    float *vocalR;

    // Monotonic logical frame counters (SPSC ring indices = pos % capacity).
    // Strict SPSC ownership: only producer writes `writePos`, only render thread writes `readPos`.
    // Control-thread resets publish `resetReadFloor` instead of racing on `readPos`.
    _Atomic uint64_t writePos;
    _Atomic uint64_t readPos;
    _Atomic uint64_t resetReadFloor;

    // Stream frame coordinate corresponding to logical index 0 after the latest reset.
    // Set by the producer when writing the first block of a generation (anchorValid == 1).
    _Atomic int64_t anchorStreamFrame;
    _Atomic uint64_t anchorLogicalPos;
    _Atomic bool anchorValid;

    // Reset handshake: producer/control requests reset by bumping resetRequested;
    // render thread drains/acknowledges via resetAcked without locks.
    _Atomic uint64_t generationID;
    _Atomic uint64_t resetVersion;
    _Atomic uint64_t appliedResetVersion;
    _Atomic bool pendingSeekFadeIn;

    // Control atomics
    _Atomic float targetVocalGain;
    _Atomic bool mixEnabled;
    _Atomic bool seekMute;
    _Atomic uint32_t seekMuteBudget;
    _Atomic int64_t armStartFrame;
    _Atomic uint32_t underrunRecoveryFrames;
    _Atomic int32_t state;
    _Atomic bool underrunFlag;
    _Atomic int64_t consumedFrame;

    // Render-thread-only DSP smoothing state
    float currentVocalGain;
    float wetMix; // 0.0 = pure bypass, 1.0 = pure separated mix
    float lastSepL;
    float lastSepR;
    float lastOutL;
    float lastOutR;
    float seekMuteGain;
    float seekMuteFadeStep;
    float crossfadeInStep;
    float crossfadeOutStep;
    float underrunFadeStep;
    uint32_t seekFadeRemaining;
    uint32_t seekFadeTotal;

    // Lock-free one-shot bypass snapshot for encoder-delay cross-correlation
    // 0 = idle, 1 = requested, 2 = writing, 3 = ready
    _Atomic int32_t snapshotState;
    _Atomic uint32_t snapshotTargetFrames;
    _Atomic uint32_t snapshotCapturedFrames;
    _Atomic int64_t snapshotStartFrame;
    float snapshotMono[VOCAL_RB_SNAPSHOT_CAP];
};

static inline float clampf_unit(float x) {
    if (x < 0.0f) return 0.0f;
    if (x > 1.0f) return 1.0f;
    return x;
}

static inline float cosine_blend(float t) {
    float c = clampf_unit(t);
    return 0.5f * (1.0f - cosf(c * (float)M_PI));
}

VocalRingBuffer *vocal_ring_buffer_create(uint32_t capacityFrames, double sampleRate) {
    if (capacityFrames == 0 || sampleRate <= 0.0) {
        return NULL;
    }

    VocalRingBuffer *rb = (VocalRingBuffer *)calloc(1, sizeof(VocalRingBuffer));
    if (!rb) return NULL;

    rb->capacity = capacityFrames;
    rb->sampleRate = sampleRate;

    rb->instL = (float *)calloc(capacityFrames, sizeof(float));
    rb->instR = (float *)calloc(capacityFrames, sizeof(float));
    rb->vocalL = (float *)calloc(capacityFrames, sizeof(float));
    rb->vocalR = (float *)calloc(capacityFrames, sizeof(float));

    if (!rb->instL || !rb->instR || !rb->vocalL || !rb->vocalR) {
        vocal_ring_buffer_destroy(rb);
        return NULL;
    }

    atomic_init(&rb->writePos, 0);
    atomic_init(&rb->readPos, 0);
    atomic_init(&rb->resetReadFloor, 0);
    atomic_init(&rb->anchorStreamFrame, 0);
    atomic_init(&rb->anchorLogicalPos, 0);
    atomic_init(&rb->anchorValid, false);

    atomic_init(&rb->generationID, 1);
    atomic_init(&rb->resetVersion, 0);
    atomic_init(&rb->appliedResetVersion, 0);
    atomic_init(&rb->pendingSeekFadeIn, false);

    // Default sliderValue = 0.25 -> -19.5 dB -> ~0.1059
    float defaultGain = powf(10.0f, (-26.0f + 26.0f * 0.25f) / 20.0f);
    atomic_init(&rb->targetVocalGain, defaultGain);
    atomic_init(&rb->mixEnabled, false);
    atomic_init(&rb->seekMute, false);
    atomic_init(&rb->seekMuteBudget, 0);
    atomic_init(&rb->armStartFrame, -1);
    atomic_init(&rb->underrunRecoveryFrames, (uint32_t)(sampleRate * 2.0));
    atomic_init(&rb->state, VOCAL_MIXER_BYPASS);
    atomic_init(&rb->underrunFlag, false);
    atomic_init(&rb->consumedFrame, 0);

    rb->currentVocalGain = defaultGain;
    rb->wetMix = 0.0f;
    rb->lastOutL = 0.0f;
    rb->lastOutR = 0.0f;
    rb->seekMuteGain = 1.0f;
    // 15ms click-free fade-out into seek mute, 120ms musical cosine fade-in on seek resume,
    // 50ms cold-start crossfade in, 35ms fade out, 20ms underrun fallback
    rb->seekMuteFadeStep = 1.0f / fmaxf(1.0f, (float)(sampleRate * 0.015));
    rb->crossfadeInStep = 1.0f / fmaxf(1.0f, (float)(sampleRate * 0.050));
    rb->crossfadeOutStep = 1.0f / fmaxf(1.0f, (float)(sampleRate * 0.035));
    rb->underrunFadeStep = 1.0f / fmaxf(1.0f, (float)(sampleRate * 0.020));
    rb->seekFadeRemaining = 0;
    rb->seekFadeTotal = (uint32_t)fmaxf(1.0f, (float)(sampleRate * 0.120));

    atomic_init(&rb->snapshotState, 0);
    atomic_init(&rb->snapshotTargetFrames, 0);
    atomic_init(&rb->snapshotCapturedFrames, 0);
    atomic_init(&rb->snapshotStartFrame, 0);

    return rb;
}

void vocal_ring_buffer_destroy(VocalRingBuffer *rb) {
    if (!rb) return;
    free(rb->instL);
    free(rb->instR);
    free(rb->vocalL);
    free(rb->vocalR);
    free(rb);
}

static inline uint64_t effective_read_pos(const VocalRingBuffer *rb) {
    uint64_t r = atomic_load_explicit(&rb->readPos, memory_order_acquire);
    uint64_t floor = atomic_load_explicit(&rb->resetReadFloor, memory_order_acquire);
    return floor > r ? floor : r;
}

uint64_t vocal_ring_buffer_reset(VocalRingBuffer *rb, bool applyFadeIn) {
    uint64_t nextGen = atomic_fetch_add_explicit(&rb->generationID, 1, memory_order_acq_rel) + 1;

    // Publish resetReadFloor instead of mutating readPos from a non-render thread,
    // preserving the single-writer SPSC invariant for readPos.
    uint64_t w = atomic_load_explicit(&rb->writePos, memory_order_acquire);
    atomic_store_explicit(&rb->resetReadFloor, w, memory_order_release);
    atomic_store_explicit(&rb->anchorValid, false, memory_order_release);
    atomic_store_explicit(&rb->underrunFlag, false, memory_order_release);
    atomic_store_explicit(&rb->pendingSeekFadeIn, applyFadeIn, memory_order_release);
    atomic_fetch_add_explicit(&rb->resetVersion, 1, memory_order_acq_rel);
    return nextGen;
}

uint64_t vocal_ring_buffer_generation(const VocalRingBuffer *rb) {
    return atomic_load_explicit(&rb->generationID, memory_order_acquire);
}

void vocal_ring_buffer_set_target_vocal_gain(VocalRingBuffer *rb, float gain) {
    atomic_store_explicit(&rb->targetVocalGain, clampf_unit(gain), memory_order_release);
}

float vocal_ring_buffer_get_target_vocal_gain(const VocalRingBuffer *rb) {
    return atomic_load_explicit(&rb->targetVocalGain, memory_order_acquire);
}

void vocal_ring_buffer_set_enabled(VocalRingBuffer *rb, bool enabled) {
    atomic_store_explicit(&rb->mixEnabled, enabled, memory_order_release);
    if (!enabled) {
        atomic_store_explicit(&rb->armStartFrame, -1, memory_order_release);
        atomic_store_explicit(&rb->seekMute, false, memory_order_release);
        atomic_store_explicit(&rb->seekMuteBudget, 0, memory_order_relaxed);
    }
}

void vocal_ring_buffer_set_seek_mute(VocalRingBuffer *rb, bool muted) {
    if (muted) {
        uint32_t budget = (uint32_t)(rb->sampleRate * 1.5);
        atomic_store_explicit(&rb->seekMuteBudget, budget, memory_order_relaxed);
        atomic_store_explicit(&rb->seekMute, true, memory_order_release);
    } else {
        atomic_store_explicit(&rb->seekMute, false, memory_order_release);
        atomic_store_explicit(&rb->seekMuteBudget, 0, memory_order_relaxed);
    }
}

void vocal_ring_buffer_arm(VocalRingBuffer *rb, int64_t armStartFrame) {
    atomic_store_explicit(&rb->armStartFrame, armStartFrame, memory_order_release);
    atomic_store_explicit(&rb->mixEnabled, true, memory_order_release);
}

void vocal_ring_buffer_set_underrun_recovery_frames(VocalRingBuffer *rb, uint32_t frames) {
    uint32_t clamped = frames > rb->capacity ? rb->capacity : frames;
    atomic_store_explicit(&rb->underrunRecoveryFrames, clamped, memory_order_release);
}

uint32_t vocal_ring_buffer_available_read(const VocalRingBuffer *rb) {
    uint64_t w = atomic_load_explicit(&rb->writePos, memory_order_acquire);
    uint64_t r = effective_read_pos(rb);
    if (w <= r) return 0;
    uint64_t diff = w - r;
    return diff > rb->capacity ? rb->capacity : (uint32_t)diff;
}

uint32_t vocal_ring_buffer_available_write(const VocalRingBuffer *rb) {
    uint32_t used = vocal_ring_buffer_available_read(rb);
    return used >= rb->capacity ? 0 : (rb->capacity - used);
}

int64_t vocal_ring_buffer_read_frame_index(const VocalRingBuffer *rb) {
    if (!atomic_load_explicit(&rb->anchorValid, memory_order_acquire)) {
        return -1;
    }
    uint64_t r = effective_read_pos(rb);
    uint64_t anchorPos = atomic_load_explicit(&rb->anchorLogicalPos, memory_order_acquire);
    int64_t anchorFrame = atomic_load_explicit(&rb->anchorStreamFrame, memory_order_acquire);
    return anchorFrame + (int64_t)(r - anchorPos);
}

int64_t vocal_ring_buffer_consumed_frame_index(const VocalRingBuffer *rb) {
    return atomic_load_explicit(&rb->consumedFrame, memory_order_acquire);
}

VocalMixerState vocal_ring_buffer_state(const VocalRingBuffer *rb) {
    return (VocalMixerState)atomic_load_explicit(&rb->state, memory_order_acquire);
}

bool vocal_ring_buffer_take_underrun_flag(VocalRingBuffer *rb) {
    return atomic_exchange_explicit(&rb->underrunFlag, false, memory_order_acq_rel);
}

uint32_t vocal_ring_buffer_write(
    VocalRingBuffer *rb,
    const float *instL,
    const float *instR,
    const float *vocalL,
    const float *vocalR,
    uint32_t frameCount,
    int64_t startFrame,
    uint64_t expectedGeneration
) {
    if (frameCount == 0) return 0;
    if (atomic_load_explicit(&rb->generationID, memory_order_acquire) != expectedGeneration) {
        return 0;
    }

    uint64_t w = atomic_load_explicit(&rb->writePos, memory_order_relaxed);
    uint64_t r = effective_read_pos(rb);

    uint64_t used = (w >= r) ? (w - r) : 0;
    if (used >= rb->capacity) return 0;

    uint32_t freeFrames = (uint32_t)(rb->capacity - used);
    uint32_t toWrite = frameCount < freeFrames ? frameCount : freeFrames;

    // Establish stream-frame anchor on first write after a reset.
    if (!atomic_load_explicit(&rb->anchorValid, memory_order_acquire)) {
        atomic_store_explicit(&rb->anchorStreamFrame, startFrame, memory_order_relaxed);
        atomic_store_explicit(&rb->anchorLogicalPos, w, memory_order_relaxed);
        atomic_store_explicit(&rb->anchorValid, true, memory_order_release);
    }

    uint32_t idx = (uint32_t)(w % rb->capacity);
    uint32_t firstPart = rb->capacity - idx;
    if (firstPart > toWrite) firstPart = toWrite;
    uint32_t secondPart = toWrite - firstPart;

    memcpy(rb->instL + idx, instL, firstPart * sizeof(float));
    memcpy(rb->instR + idx, instR, firstPart * sizeof(float));
    memcpy(rb->vocalL + idx, vocalL, firstPart * sizeof(float));
    memcpy(rb->vocalR + idx, vocalR, firstPart * sizeof(float));

    if (secondPart > 0) {
        memcpy(rb->instL, instL + firstPart, secondPart * sizeof(float));
        memcpy(rb->instR, instR + firstPart, secondPart * sizeof(float));
        memcpy(rb->vocalL, vocalL + firstPart, secondPart * sizeof(float));
        memcpy(rb->vocalR, vocalR + firstPart, secondPart * sizeof(float));
    }

    // Re-check generation before publishing writePos so a concurrent reset drops this chunk.
    if (atomic_load_explicit(&rb->generationID, memory_order_acquire) != expectedGeneration) {
        return 0;
    }

    atomic_store_explicit(&rb->writePos, w + toWrite, memory_order_release);
    return toWrite;
}

void vocal_ring_buffer_request_bypass_snapshot(VocalRingBuffer *rb, uint32_t maxFrames) {
    uint32_t capped = maxFrames > VOCAL_RB_SNAPSHOT_CAP ? VOCAL_RB_SNAPSHOT_CAP : maxFrames;
    if (capped == 0) return;
    atomic_store_explicit(&rb->snapshotTargetFrames, capped, memory_order_relaxed);
    atomic_store_explicit(&rb->snapshotCapturedFrames, 0, memory_order_relaxed);
    atomic_store_explicit(&rb->snapshotState, 1, memory_order_release);
}

uint32_t vocal_ring_buffer_read_bypass_snapshot(
    VocalRingBuffer *rb,
    float *outMono,
    uint32_t outCapacity,
    int64_t *outStartFrame
) {
    if (atomic_load_explicit(&rb->snapshotState, memory_order_acquire) != 3) {
        return 0;
    }
    uint32_t captured = atomic_load_explicit(&rb->snapshotCapturedFrames, memory_order_acquire);
    uint32_t toCopy = captured < outCapacity ? captured : outCapacity;
    if (toCopy > 0) {
        memcpy(outMono, rb->snapshotMono, toCopy * sizeof(float));
    }
    *outStartFrame = atomic_load_explicit(&rb->snapshotStartFrame, memory_order_acquire);
    atomic_store_explicit(&rb->snapshotState, 0, memory_order_release);
    return toCopy;
}

static inline void capture_bypass_snapshot_if_requested(
    VocalRingBuffer *rb,
    const float *interleavedBypassPCM,
    uint32_t frameCount,
    uint32_t channelCount,
    int64_t streamStartFrame
) {
    int32_t st = atomic_load_explicit(&rb->snapshotState, memory_order_acquire);
    if (st != 1 && st != 2) return;

    uint32_t target = atomic_load_explicit(&rb->snapshotTargetFrames, memory_order_relaxed);
    uint32_t captured = atomic_load_explicit(&rb->snapshotCapturedFrames, memory_order_relaxed);
    if (st == 1) {
        atomic_store_explicit(&rb->snapshotStartFrame, streamStartFrame, memory_order_relaxed);
        atomic_store_explicit(&rb->snapshotState, 2, memory_order_relaxed);
        captured = 0;
    }

    uint32_t remaining = target > captured ? (target - captured) : 0;
    uint32_t toTake = frameCount < remaining ? frameCount : remaining;

    for (uint32_t i = 0; i < toTake; ++i) {
        if (channelCount >= 2) {
            float l = interleavedBypassPCM[i * channelCount];
            float r = interleavedBypassPCM[i * channelCount + 1];
            rb->snapshotMono[captured + i] = 0.5f * (l + r);
        } else {
            rb->snapshotMono[captured + i] = interleavedBypassPCM[i * channelCount];
        }
    }

    captured += toTake;
    atomic_store_explicit(&rb->snapshotCapturedFrames, captured, memory_order_relaxed);
    if (captured >= target) {
        atomic_store_explicit(&rb->snapshotState, 3, memory_order_release);
    }
}

bool vocal_ring_buffer_process_interleaved(
    VocalRingBuffer *rb,
    float *interleavedBypassPCM,
    uint32_t frameCount,
    uint32_t channelCount,
    int64_t streamStartFrame
) {
    if (!rb || !interleavedBypassPCM || frameCount == 0 || channelCount == 0) {
        return false;
    }

    atomic_store_explicit(&rb->consumedFrame, streamStartFrame + (int64_t)frameCount, memory_order_release);
    capture_bypass_snapshot_if_requested(rb, interleavedBypassPCM, frameCount, channelCount, streamStartFrame);

    // Acknowledge pending reset cleanly on the render thread (single writer of readPos).
    uint64_t reqReset = atomic_load_explicit(&rb->resetVersion, memory_order_acquire);
    uint64_t ackReset = atomic_load_explicit(&rb->appliedResetVersion, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&rb->readPos, memory_order_relaxed);
    uint64_t resetFloor = atomic_load_explicit(&rb->resetReadFloor, memory_order_acquire);
    if (resetFloor > r) {
        r = resetFloor;
        atomic_store_explicit(&rb->readPos, r, memory_order_release);
    }
    if (reqReset != ackReset) {
        atomic_store_explicit(&rb->appliedResetVersion, reqReset, memory_order_release);
        rb->wetMix = 0.0f;
        if (atomic_exchange_explicit(&rb->pendingSeekFadeIn, false, memory_order_acq_rel)) {
            rb->seekFadeRemaining = rb->seekFadeTotal;
        }
        atomic_store_explicit(&rb->state, VOCAL_MIXER_BYPASS, memory_order_release);
    }

    bool enabled = atomic_load_explicit(&rb->mixEnabled, memory_order_acquire);
    float targetGain = atomic_load_explicit(&rb->targetVocalGain, memory_order_acquire);

    // Lossless 100% original bypass when slider is at top or Sing mode is off and fully faded out.
    bool wantsSeparated = enabled && (targetGain < 0.9995f);

    if (!wantsSeparated && rb->wetMix <= 0.0001f) {
        rb->wetMix = 0.0f;
        rb->currentVocalGain = targetGain;
        atomic_store_explicit(&rb->state, VOCAL_MIXER_BYPASS, memory_order_release);
        // Apply any requested post-seek fade-in immediately rather than leaving it pending.
        if (rb->seekFadeRemaining > 0) {
            uint32_t fadeCount = rb->seekFadeRemaining < frameCount ? rb->seekFadeRemaining : frameCount;
            for (uint32_t i = 0; i < fadeCount; ++i) {
                uint32_t done = rb->seekFadeTotal - rb->seekFadeRemaining;
                float fade = (float)done / (float)rb->seekFadeTotal;
                for (uint32_t ch = 0; ch < channelCount; ++ch) {
                    interleavedBypassPCM[i * channelCount + ch] *= fade;
                }
                rb->seekFadeRemaining -= 1;
            }
        }
        return false;
    }

    // Check buffered separated frames and align readPos to streamStartFrame.
    bool anchorValid = atomic_load_explicit(&rb->anchorValid, memory_order_acquire);
    uint64_t w = atomic_load_explicit(&rb->writePos, memory_order_acquire);
    uint64_t available = (w > r) ? (w - r) : 0;

    int64_t bufferHeadFrame = -1;
    if (anchorValid) {
        int64_t anchorFrame = atomic_load_explicit(&rb->anchorStreamFrame, memory_order_relaxed);
        uint64_t anchorPos = atomic_load_explicit(&rb->anchorLogicalPos, memory_order_relaxed);
        bufferHeadFrame = anchorFrame + (int64_t)(r - anchorPos);
    }

    // If buffer head is behind streamStartFrame by a reasonable drift (not a wild seek jump),
    // advance readPos to catch up cleanly without wiping freshly buffered seek targets.
    if (anchorValid && available > 0 && bufferHeadFrame < streamStartFrame) {
        uint64_t lag = (uint64_t)(streamStartFrame - bufferHeadFrame);
        if (lag <= (uint64_t)rb->capacity) {
            uint64_t skip = lag < available ? lag : available;
            r += skip;
            available -= skip;
            bufferHeadFrame += (int64_t)skip;
            atomic_store_explicit(&rb->readPos, r, memory_order_release);
        }
    }

    // Determine whether we have aligned separated audio covering this callback slice.
    int64_t armFrame = atomic_load_explicit(&rb->armStartFrame, memory_order_acquire);
    VocalMixerState curState = (VocalMixerState)atomic_load_explicit(&rb->state, memory_order_relaxed);

    bool alignedAvailable = anchorValid
        && available > 0
        && bufferHeadFrame >= streamStartFrame
        && bufferHeadFrame < (streamStartFrame + (int64_t)frameCount);

    // If we are in UNDERRUN_FALLBACK, require recovery threshold (default 2s) before re-entering.
    if (curState == VOCAL_MIXER_UNDERRUN_FALLBACK) {
        uint32_t recovery = atomic_load_explicit(&rb->underrunRecoveryFrames, memory_order_acquire);
        if (available < recovery) {
            alignedAvailable = false;
        }
    }

    bool anyWetRendered = false;
    bool seekMuted = wantsSeparated && atomic_load_explicit(&rb->seekMute, memory_order_acquire);
    uint32_t seekMuteBudget = seekMuted ? atomic_load_explicit(&rb->seekMuteBudget, memory_order_relaxed) : 0;

    for (uint32_t i = 0; i < frameCount; ++i) {
        int64_t currentFrame = streamStartFrame + (int64_t)i;

        // One-pole low-pass gain smoothing
        rb->currentVocalGain += (targetGain - rb->currentVocalGain) * VOCAL_RB_GAIN_SMOOTH_ALPHA;

        bool frameHasSeparated = false;
        float sepL = 0.0f;
        float sepR = 0.0f;

        if (alignedAvailable && available > 0 && bufferHeadFrame == currentFrame) {
            uint32_t idx = (uint32_t)(r % rb->capacity);
            sepL = rb->instL[idx] + rb->vocalL[idx] * rb->currentVocalGain;
            sepR = rb->instR[idx] + rb->vocalR[idx] * rb->currentVocalGain;
            rb->lastSepL = sepL;
            rb->lastSepR = sepR;
            r += 1;
            available -= 1;
            bufferHeadFrame += 1;
            frameHasSeparated = true;
        }

        // During a Sing-mode seek, smoothly fade out previous output to silence over 10ms
        // instead of hard-cutting (which causes a pop) or leaking original vocals, then snap
        // directly into wet mix with a click-free cosine fade-in once separated frames arrive.
        if (seekMuted) {
            bool pastArmFrame = (armFrame < 0) || (currentFrame >= armFrame);
            if (frameHasSeparated && pastArmFrame) {
                seekMuted = false;
                seekMuteBudget = 0;
                atomic_store_explicit(&rb->seekMute, false, memory_order_release);
                atomic_store_explicit(&rb->seekMuteBudget, 0, memory_order_relaxed);
                rb->seekMuteGain = 1.0f;
                rb->wetMix = 1.0f;
                rb->seekFadeRemaining = rb->seekFadeTotal;
                curState = VOCAL_MIXER_ACTIVE;
            } else if (seekMuteBudget > 0) {
                seekMuteBudget -= 1;
                if (rb->seekMuteGain > 0.0f) {
                    rb->seekMuteGain -= rb->seekMuteFadeStep;
                    if (rb->seekMuteGain < 0.0f) rb->seekMuteGain = 0.0f;
                    float g = cosine_blend(rb->seekMuteGain);
                    rb->lastOutL *= 0.988f;
                    rb->lastOutR *= 0.988f;
                    if (channelCount >= 2) {
                        interleavedBypassPCM[i * channelCount] = rb->lastOutL * g;
                        interleavedBypassPCM[i * channelCount + 1] = rb->lastOutR * g;
                    } else {
                        interleavedBypassPCM[i] = rb->lastOutL * g;
                    }
                } else {
                    for (uint32_t ch = 0; ch < channelCount; ++ch) {
                        interleavedBypassPCM[i * channelCount + ch] = 0.0f;
                    }
                    rb->lastOutL = 0.0f;
                    rb->lastOutR = 0.0f;
                }
                curState = VOCAL_MIXER_ARMED;
                continue;
            } else {
                // Safety valve expired: release mute cleanly back to bypass
                seekMuted = false;
                atomic_store_explicit(&rb->seekMute, false, memory_order_release);
                atomic_store_explicit(&rb->seekMuteBudget, 0, memory_order_relaxed);
                rb->seekMuteGain = 1.0f;
                rb->seekFadeRemaining = rb->seekFadeTotal;
            }
        } else {
            rb->seekMuteGain = 1.0f;
        }

        // State & wetMix transitions
        if (!wantsSeparated) {
            if (rb->wetMix > 0.0f) {
                rb->wetMix -= rb->crossfadeOutStep;
                if (rb->wetMix <= 0.0f) {
                    rb->wetMix = 0.0f;
                    curState = VOCAL_MIXER_BYPASS;
                } else {
                    curState = VOCAL_MIXER_FADING_OUT;
                }
            } else {
                curState = VOCAL_MIXER_BYPASS;
            }
        } else if (frameHasSeparated) {
            bool pastArmFrame = (armFrame < 0) || (currentFrame >= armFrame);
            if (pastArmFrame) {
                if (rb->wetMix < 1.0f) {
                    rb->wetMix += rb->crossfadeInStep;
                    if (rb->wetMix >= 1.0f) {
                        rb->wetMix = 1.0f;
                        curState = VOCAL_MIXER_ACTIVE;
                    } else {
                        curState = VOCAL_MIXER_FADING_IN;
                    }
                } else {
                    curState = VOCAL_MIXER_ACTIVE;
                }
            } else {
                curState = VOCAL_MIXER_ARMED;
            }
        } else {
            // Wanted separated audio, but buffer ran dry or hasn't reached stream frame yet.
            if (rb->wetMix > 0.0f) {
                // Graceful 20ms underrun fade back to bypass (never output silence).
                rb->wetMix -= rb->underrunFadeStep;
                if (rb->wetMix <= 0.0f) {
                    rb->wetMix = 0.0f;
                    curState = VOCAL_MIXER_UNDERRUN_FALLBACK;
                    atomic_store_explicit(&rb->underrunFlag, true, memory_order_release);
                } else {
                    curState = VOCAL_MIXER_UNDERRUN_FALLBACK;
                }
            } else if (curState != VOCAL_MIXER_UNDERRUN_FALLBACK) {
                curState = VOCAL_MIXER_ARMED;
            }
        }

        float mix = cosine_blend(rb->wetMix);
        if (mix > 0.0001f) {
            if (!frameHasSeparated) {
                // Hold & gently decay last separated sample across the 20ms underrun fade-out
                // so the transition back to bypass has zero step discontinuity.
                rb->lastSepL *= 0.995f;
                rb->lastSepR *= 0.995f;
                sepL = rb->lastSepL;
                sepR = rb->lastSepR;
            } else {
                anyWetRendered = true;
            }
            float invMix = 1.0f - mix;
            if (channelCount >= 2) {
                float byL = interleavedBypassPCM[i * channelCount];
                float byR = interleavedBypassPCM[i * channelCount + 1];
                interleavedBypassPCM[i * channelCount] = byL * invMix + sepL * mix;
                interleavedBypassPCM[i * channelCount + 1] = byR * invMix + sepR * mix;
            } else {
                float byM = interleavedBypassPCM[i];
                float sepM = 0.5f * (sepL + sepR);
                interleavedBypassPCM[i] = byM * invMix + sepM * mix;
            }
        }

        // Apply short cosine Fade-In after a Seek reset to guarantee click-free recovery.
        if (rb->seekFadeRemaining > 0) {
            uint32_t done = rb->seekFadeTotal - rb->seekFadeRemaining;
            float fade = cosine_blend((float)done / (float)rb->seekFadeTotal);
            for (uint32_t ch = 0; ch < channelCount; ++ch) {
                interleavedBypassPCM[i * channelCount + ch] *= fade;
            }
            rb->seekFadeRemaining -= 1;
        }

        rb->lastOutL = interleavedBypassPCM[i * channelCount];
        rb->lastOutR = (channelCount >= 2) ? interleavedBypassPCM[i * channelCount + 1] : rb->lastOutL;
    }

    if (seekMuted) {
        atomic_store_explicit(&rb->seekMuteBudget, seekMuteBudget, memory_order_relaxed);
    }
    if (atomic_load_explicit(&rb->resetVersion, memory_order_acquire) == reqReset) {
        atomic_store_explicit(&rb->readPos, r, memory_order_release);
    }
    atomic_store_explicit(&rb->state, (int32_t)curState, memory_order_release);

    return anyWetRendered || curState == VOCAL_MIXER_ACTIVE || curState == VOCAL_MIXER_FADING_IN;
}

// MARK: - Lock-Free Real-Time Audio Render Slot

struct VocalRenderSlot {
    _Atomic(VocalRingBuffer *) buffer;
    _Atomic bool activelyRendering;
};

VocalRenderSlot *vocal_render_slot_create(void) {
    VocalRenderSlot *slot = (VocalRenderSlot *)calloc(1, sizeof(VocalRenderSlot));
    if (!slot) return NULL;
    atomic_init(&slot->buffer, NULL);
    atomic_init(&slot->activelyRendering, false);
    return slot;
}

void vocal_render_slot_destroy(VocalRenderSlot *slot) {
    if (!slot) return;
    free(slot);
}

void vocal_render_slot_set_buffer(VocalRenderSlot *slot, VocalRingBuffer *rb) {
    if (!slot) return;
    atomic_store_explicit(&slot->buffer, rb, memory_order_release);
    if (!rb) {
        atomic_store_explicit(&slot->activelyRendering, false, memory_order_release);
    }
}

bool vocal_render_slot_is_actively_rendering(const VocalRenderSlot *slot) {
    if (!slot) return false;
    return atomic_load_explicit(&slot->activelyRendering, memory_order_acquire);
}

bool vocal_render_slot_process_interleaved(
    VocalRenderSlot *slot,
    float *interleavedBypassPCM,
    uint32_t frameCount,
    uint32_t channelCount,
    int64_t streamStartFrame
) {
    if (!slot) return false;
    VocalRingBuffer *rb = atomic_load_explicit(&slot->buffer, memory_order_acquire);
    if (!rb) {
        if (atomic_load_explicit(&slot->activelyRendering, memory_order_relaxed)) {
            atomic_store_explicit(&slot->activelyRendering, false, memory_order_release);
        }
        return false;
    }
    bool active = vocal_ring_buffer_process_interleaved(
        rb,
        interleavedBypassPCM,
        frameCount,
        channelCount,
        streamStartFrame
    );
    if (atomic_load_explicit(&slot->activelyRendering, memory_order_relaxed) != active) {
        atomic_store_explicit(&slot->activelyRendering, active, memory_order_release);
    }
    return active;
}

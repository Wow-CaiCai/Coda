import Foundation
#if os(iOS)
import AVFoundation
#else
import CoreAudio
#endif

/// Reads the current hardware audio output latency (including Bluetooth / AirPods A2DP
/// buffering on iOS and CoreAudio device/stream latency on macOS) for lyric sync while
/// real-time vocal separation is active.
///
/// Crucially caches the value off the main thread because `AVAudioSession.outputLatency`
/// performs a synchronous XPC IPC to `mediaserverd` that would drop 120 fps animation
/// frames if invoked on every display tick inside `PlayerService.livePlaybackTime`.
enum AudioOutputLatency {
    private static let lock = NSLock()
    private static var cachedValue: TimeInterval = 0
    private static var hasInitialized = false
    private static var isRefreshing = false
    private static var needsAnotherRefresh = false
    private static let refreshQueue = DispatchQueue(label: "coda.audio.latency", qos: .utility)

    /// Lock-light O(1) read safe to call at 120 Hz on the main thread (zero IPC).
    static func currentSeconds() -> TimeInterval {
        lock.lock()
        let value = cachedValue
        let shouldRefresh = !hasInitialized && !isRefreshing
        lock.unlock()
        if shouldRefresh {
            refreshAsync(force: false)
        }
        return value
    }

    /// Refreshes the cached hardware output latency asynchronously off the main thread.
    /// Call on audio route changes, interruptions, engine config changes, and Sing activation.
    static func refreshAsync(force: Bool = true) {
        lock.lock()
        if isRefreshing {
            if force {
                needsAnotherRefresh = true
            }
            lock.unlock()
            return
        }
        isRefreshing = true
        needsAnotherRefresh = false
        lock.unlock()
        refreshQueue.async {
            while true {
                let measured = measureHardwareLatencySeconds()
                lock.lock()
                cachedValue = measured
                hasInitialized = true
                if needsAnotherRefresh {
                    needsAnotherRefresh = false
                    lock.unlock()
                    continue
                }
                isRefreshing = false
                lock.unlock()
                return
            }
        }
    }

    private static func measureHardwareLatencySeconds() -> TimeInterval {
        #if os(iOS)
        let latency = AVAudioSession.sharedInstance().outputLatency
        return latency.isFinite && latency > 0 ? latency : 0
        #else
        return macOSDefaultOutputLatencySeconds()
        #endif
    }

    #if os(macOS)
    private static func macOSDefaultOutputLatencySeconds() -> TimeInterval {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddress,
            0, nil,
            &size,
            &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return 0
        }

        var sampleRate: Float64 = 44_100
        var srSize = UInt32(MemoryLayout<Float64>.size)
        var srAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(deviceID, &srAddress, 0, nil, &srSize, &sampleRate)
        guard sampleRate > 0 else { return 0 }

        var deviceLatencyFrames: UInt32 = 0
        var latencySize = UInt32(MemoryLayout<UInt32>.size)
        var latencyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyLatency,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(deviceID, &latencyAddress, 0, nil, &latencySize, &deviceLatencyFrames)

        var safetyOffsetFrames: UInt32 = 0
        var safetySize = UInt32(MemoryLayout<UInt32>.size)
        var safetyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertySafetyOffset,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(deviceID, &safetyAddress, 0, nil, &safetySize, &safetyOffsetFrames)

        // Query first output stream latency if present
        var streamLatencyFrames: UInt32 = 0
        var streamsAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(deviceID, &streamsAddress, 0, nil, &streamsSize) == noErr,
           streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) {
            let count = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
            var streamIDs = [AudioStreamID](repeating: 0, count: count)
            if AudioObjectGetPropertyData(deviceID, &streamsAddress, 0, nil, &streamsSize, &streamIDs) == noErr,
               let firstStream = streamIDs.first {
                var sLatency: UInt32 = 0
                var sSize = UInt32(MemoryLayout<UInt32>.size)
                var sAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyLatency,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                if AudioObjectGetPropertyData(firstStream, &sAddr, 0, nil, &sSize, &sLatency) == noErr {
                    streamLatencyFrames = sLatency
                }
            }
        }

        let totalFrames = Double(deviceLatencyFrames) + Double(safetyOffsetFrames) + Double(streamLatencyFrames)
        let seconds = totalFrames / sampleRate
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }
    #endif
}

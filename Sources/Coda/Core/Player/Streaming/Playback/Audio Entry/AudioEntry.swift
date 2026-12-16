//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation

public struct AudioEntryId: Equatable {
    var unique = UUID()
    public var id: String
}

class AudioEntry {
    private let estimationMinPackets = 2
    private let estimationMinPacketsPreferred = 64

    let lock = UnfairLock()

    weak var delegate: AudioStreamSourceDelegate?

    let id: AudioEntryId

    /// The sample rate from the `audioStreamFormat`
    var sampleRate: Float

    /// The type read from the stream's first bytes, which outranks the
    /// server's Content-Type and the address's extension.
    var sniffedFileHint: AudioFileTypeID?

    var audioFileHint: AudioFileTypeID {
        sniffedFileHint ?? source.audioFileHint
    }

    var length: Int {
        source.length
    }

    var progress: Double {
        lock.lock(); defer { lock.unlock() }
        return seekTime + (Double(framesState.played) / outputAudioFormat.sampleRate)
    }

    var framesPlayed: Int {
        lock.lock(); defer { lock.unlock() }
        return framesState.played
    }

    var audioStreamFormat = AudioStreamBasicDescription()

    /// Hold the seek time, if a seek was requested
    var seekTime: Double

    private(set) var seekRequest: SeekRequest
    private(set) var audioStreamState: AudioStreamState
    private(set) var framesState: EntryFramesState
    private(set) var processedPacketsState: ProcessedPacketsState

    var packetDuration: Double

    private var averagePacketByteSize: Double {
        let packets = processedPacketsState
        guard !packets.isEmpty else { return 0 }
        return Double(packets.sizeTotal / packets.count)
    }

    private let source: CoreAudioStreamSource
    private let outputAudioFormat: AVAudioFormat

    init(source: CoreAudioStreamSource, entryId: AudioEntryId, outputAudioFormat: AVAudioFormat) {
        self.source = source
        self.outputAudioFormat = outputAudioFormat
        id = entryId

        seekTime = 0.0
        seekRequest = SeekRequest()
        processedPacketsState = ProcessedPacketsState()
        framesState = EntryFramesState()
        audioStreamState = AudioStreamState()
        sampleRate = 0
        packetDuration = 0
    }

    func close() {
        source.delegate = nil
        source.close()
    }

    func suspend() {
        source.suspend()
    }

    func resume() {
        source.resume()
    }

    func seek(at offset: Int) {
        seekTableLock.withLock {
            // The table is read only from bytes that arrive in order from byte 0.
            if seekTableCollector.isCollecting {
                if offset == 0 { seekTableCollector = FLACSeekTableCollector() } else { seekTableCollector.abandon() }
            }
        }
        source.delegate = self
        source.seek(at: offset)
    }

    /// Separate from `lock` so FLAC header parsing on `sourceQueue` never contends
    /// with the CoreAudio real-time render thread.
    private let seekTableLock = UnfairLock()
    /// The FLAC seek table read from the start of this entry's stream.
    private var seekTableCollector = FLACSeekTableCollector()

    var flacSeekTable: FLACSeekTable? {
        seekTableLock.withLock { seekTableCollector.table }
    }

    // Some fragmented MP4s with roll recovery metadata report just the first
    // fragment in PacketTableInfo. Check the top-level SegmentIndexBox before
    // using that frame count for gapless trimming. Only the source queue scans.
    private var mp4Prefix = Data()
    private var mp4Offset = 0
    private var scanningMP4 = true
    private(set) var segmentTimes: (first: Double, total: Double)?

    private func readSegmentIndex(_ bytes: Data) {
        guard scanningMP4 else { return }
        let limit = 64 * 1024
        mp4Prefix.append(bytes.prefix(limit - mp4Prefix.count))
        defer {
            if !scanningMP4 || mp4Prefix.count == limit {
                scanningMP4 = false
                mp4Prefix = Data()
            }
        }
        func u32(_ index: Int) -> Int {
            Int(mp4Prefix.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: index, as: UInt32.self).bigEndian })
        }
        while mp4Offset + 8 <= mp4Prefix.count {
            let offset = mp4Offset
            let size = u32(offset), type = u32(offset + 4)
            guard size >= 8, size <= limit - offset, type != Atoms.mdat, type != Atoms.fourCcToInt("moof") else {
                scanningMP4 = false
                return
            }
            guard offset + size <= mp4Prefix.count else { return }
            mp4Offset += size
            guard type == Atoms.fourCcToInt("sidx") else { continue }
            scanningMP4 = false
            guard size >= 32, mp4Prefix[offset + 8] <= 1 else { return }
            let scale = Double(u32(offset + 16))
            let header = mp4Prefix[offset + 8] == 0 ? 32 : 40
            guard scale > 0, size >= header else { return }
            let count = u32(offset + header - 4) & 0xffff
            guard count > 1, size == header + count * 12 else { return }
            let start = offset + header
            var total = 0
            for index in 0..<count {
                let reference = start + index * 12
                let duration = u32(reference + 4)
                guard (1..<0x80000000).contains(u32(reference)), duration > 0 else { return }
                total += duration
            }
            lock.withLock { segmentTimes = (Double(u32(start + 4)) / scale, Double(total) / scale) }
            return
        }
    }

    /// Bytes just delivered by the source, in order.
    func noteStreamBytes(_ data: Data) {
        if audioFileHint == kAudioFileMPEG4Type || audioFileHint == kAudioFileM4AType {
            readSegmentIndex(data)
            return
        }
        guard audioFileHint == kAudioFileFLACType else { return }
        seekTableLock.withLock {
            if seekTableCollector.isCollecting { seekTableCollector.append(data) }
        }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        framesState.played = 0
        framesState.queued = 0
        framesState.lastFrameQueued = -1
    }

    func has(same source: CoreAudioStreamSource) -> Bool {
        source === self.source
    }

    func calculatedBitrate() -> Double {
        lock.lock(); defer { lock.unlock() }
        let packets = processedPacketsState
        if packetDuration > 0 {
            let packetsCount = packets.count
            if packetsCount > estimationMinPacketsPreferred ||
                (audioStreamFormat.mBytesPerFrame == 0 && packetsCount > estimationMinPackets)
            {
                return averagePacketByteSize / packetDuration * 8
            }
        }
        return (Double(audioStreamFormat.mBytesPerFrame) * audioStreamFormat.mSampleRate) * 8
    }

    func progressInFrames() -> Float {
        lock.lock(); defer { lock.unlock() }
        return (Float(seekTime) * Float(audioStreamFormat.mSampleRate)) + Float(framesState.played)
    }

    func duration(allowEstimate: Bool = true) -> Double {
        lock.lock()
        guard sampleRate > 0 else {
            lock.unlock()
            return 0
        }

        if let table = audioStreamState.packetTableInfo, table.mNumberValidFrames > 0 {
            let duration = Double(table.mNumberValidFrames) / audioStreamFormat.mSampleRate
            lock.unlock()
            return duration
        }
        if let segmentTimes {
            lock.unlock()
            return segmentTimes.total
        }
        if let audioDataPacketOffset = audioStreamState.dataPacketOffset {
            let framesPerPacket = UInt64(audioStreamFormat.mFramesPerPacket)
            if audioDataPacketOffset > 0, framesPerPacket > 0 {
                let duration = Double(audioDataPacketOffset * framesPerPacket) / audioStreamFormat.mSampleRate
                lock.unlock()
                return duration
            }
        }
        lock.unlock()
        guard allowEstimate else { return 0 }
        let calculatedBitrate = self.calculatedBitrate()
        if calculatedBitrate < 1.0 || source.length == 0 {
            return 0
        }
        return Double(audioDataLengthBytes()) / (calculatedBitrate / 8)
    }

    func audioDataLengthBytes() -> UInt {
        if let byteCount = audioStreamState.dataByteCount {
            return UInt(byteCount)
        }
        guard source.length > 0 else { return 0 }
        return UInt(source.length) - UInt(audioStreamState.dataOffset)
    }
}

extension AudioEntry: AudioStreamSourceDelegate {
    func dataAvailable(source: CoreAudioStreamSource, data: Data) {
        delegate?.dataAvailable(source: source, data: data)
    }

    func errorOccurred(source: CoreAudioStreamSource, error: Error) {
        delegate?.errorOccurred(source: source, error: error)
    }

    func endOfFileOccurred(source: CoreAudioStreamSource) {
        delegate?.endOfFileOccurred(source: source)
    }

    func metadataReceived(data: [String: String]) {
        delegate?.metadataReceived(data: data)
    }
}

extension AudioEntry: Equatable {
    public static func == (lhs: AudioEntry, rhs: AudioEntry) -> Bool {
        lhs.id == rhs.id
    }
}

extension AudioEntry: CustomDebugStringConvertible {
    public var debugDescription: String {
        "[AudioEntry: \(id)]"
    }
}

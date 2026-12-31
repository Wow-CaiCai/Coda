import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import ReplayKit

/// ReplayKit Broadcast Upload Extension.
/// Captures frames from the active game (e.g. 欢乐斗地主), crops the normalized hand/opponent regions
/// before rendering to CGImage to stay well under iOS's 50 MB extension memory limit,
/// runs either NCC template matching or Vision OCR, and persists state via App Group `SharedStore`.
final class SampleHandler: RPBroadcastSampleHandler {
    private let sharedStore = SharedStore.shared
    private let templateStore = CardTemplateStore.shared
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])

    private var lastSampleTimestamp: TimeInterval = 0
    private var lastCommandTimestamp: TimeInterval = 0
    private var cachedTemplates: [CardTemplateSlot: CGImage] = [:]
    private var templatesLastLoaded: TimeInterval = 0

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        var state = sharedStore.loadState()
        state.isBroadcastActive = true
        state.isMonitoring = true
        state.statusMessage = "录屏已开启，等待游戏开始后点击「识别手牌」"
        sharedStore.saveState(state)
        cachedTemplates = templateStore.loadAllTemplates()
        templatesLastLoaded = Date().timeIntervalSince1970
    }

    override func broadcastPaused() {
        var state = sharedStore.loadState()
        state.isMonitoring = false
        state.statusMessage = "录屏已暂停"
        sharedStore.saveState(state)
    }

    override func broadcastResumed() {
        var state = sharedStore.loadState()
        state.isMonitoring = true
        state.statusMessage = "录屏已恢复"
        sharedStore.saveState(state)
    }

    override func broadcastFinished() {
        var state = sharedStore.loadState()
        state.isBroadcastActive = false
        state.statusMessage = "录屏已结束"
        sharedStore.saveState(state)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }

        let now = Date().timeIntervalSince1970
        let config = sharedStore.loadConfig()

        // Check pending commands from the main app even between poll intervals.
        var pendingCommand: RecorderCommand?
        if let (cmd, ts) = sharedStore.consumeCommand(after: lastCommandTimestamp) {
            pendingCommand = cmd
            lastCommandTimestamp = ts
        }

        if pendingCommand == nil && (now - lastSampleTimestamp) < max(0.5, config.pollIntervalSeconds) {
            return
        }

        autoreleasepool {
            var state = sharedStore.loadState()
            state.isBroadcastActive = true

            if let cmd = pendingCommand {
                switch cmd {
                case .resetRound:
                    state.startNewRound()
                    sharedStore.saveState(state)
                    return
                case .pause:
                    state.isMonitoring = false
                    state.statusMessage = "已暂停识别"
                    sharedStore.saveState(state)
                    return
                case .resume:
                    state.isMonitoring = true
                    state.statusMessage = "继续识别中"
                    sharedStore.saveState(state)
                case .initializeHand:
                    state.isMonitoring = true
                    break
                }
            }

            guard state.isMonitoring else { return }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            lastSampleTimestamp = now

            // Reload custom templates periodically (every 10s) so edits in Template Studio take effect live.
            if config.recognitionMode == .templateMatching && (now - templatesLastLoaded > 10.0) {
                cachedTemplates = templateStore.loadAllTemplates()
                templatesLastLoaded = now
            }

            let oriented = orientedCIImage(from: pixelBuffer, sampleBuffer: sampleBuffer)
            let frameW = Int(oriented.extent.width.rounded())
            let frameH = Int(oriented.extent.height.rounded())
            guard frameW > 0, frameH > 0 else { return }

            let scaleRatio = config.scaleRatio(forFrameWidth: frameW, height: frameH)

            if pendingCommand == .initializeHand {
                if let handImage = cropCGImage(from: oriented, region: config.handRegion, frameWidth: frameW, frameHeight: frameH) {
                    let handCounts = detect(
                        in: handImage,
                        isHandCard: true,
                        scaleRatio: scaleRatio,
                        config: config
                    )
                    state.initializeWithHand(handCounts, timestamp: now)
                    sharedStore.saveState(state)
                }
                return
            }

            let p1Image = cropCGImage(from: oriented, region: config.player1Region, frameWidth: frameW, frameHeight: frameH)
            let p2Image = cropCGImage(from: oriented, region: config.player2Region, frameWidth: frameW, frameHeight: frameH)

            let p1Counts = p1Image.map { detect(in: $0, isHandCard: false, scaleRatio: scaleRatio, config: config) } ?? CardRank.emptyCounts()
            let p2Counts = p2Image.map { detect(in: $0, isHandCard: false, scaleRatio: scaleRatio, config: config) } ?? CardRank.emptyCounts()

            state.applyPlayedFrame(player1: p1Counts, player2: p2Counts, timestamp: now)
            sharedStore.saveState(state)
        }
    }

    private func detect(
        in regionImage: CGImage,
        isHandCard: Bool,
        scaleRatio: Double,
        config: CardDetectionConfig
    ) -> [Int] {
        switch config.recognitionMode {
        case .templateMatching:
            if cachedTemplates.isEmpty {
                return CardRank.emptyCounts()
            }
            return CardDetectionEngine.findMatches(
                in: regionImage,
                templates: cachedTemplates,
                threshold: config.matchThreshold,
                isHandCard: isHandCard,
                scaleRatio: scaleRatio,
                config: config
            )
        case .visionOCR:
            return VisionTextCardDetector.findMatches(in: regionImage)
        }
    }

    private func orientedCIImage(from pixelBuffer: CVPixelBuffer, sampleBuffer: CMSampleBuffer) -> CIImage {
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        if let raw = CMGetAttachment(
            sampleBuffer,
            key: RPVideoSampleOrientationKey as CFString,
            attachmentModeOut: nil
        ) as? NSNumber,
           let orientation = CGImagePropertyOrientation(rawValue: raw.uint32Value) {
            image = image.oriented(orientation)
        }
        let extent = image.extent
        if extent.origin != .zero {
            image = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        }
        return image
    }

    /// Crops a top-left normalized region from a bottom-left `CIImage` before rasterizing.
    private func cropCGImage(
        from image: CIImage,
        region: NormalizedRegion,
        frameWidth: Int,
        frameHeight: Int
    ) -> CGImage? {
        let topLeft = region.pixelRect(inWidth: frameWidth, height: frameHeight)
        let ciRect = CGRect(
            x: topLeft.origin.x,
            y: CGFloat(frameHeight) - (topLeft.origin.y + topLeft.height),
            width: topLeft.width,
            height: topLeft.height
        ).intersection(image.extent)
        guard !ciRect.isNull, ciRect.width >= 2, ciRect.height >= 2 else { return nil }
        return ciContext.createCGImage(image, from: ciRect)
    }
}

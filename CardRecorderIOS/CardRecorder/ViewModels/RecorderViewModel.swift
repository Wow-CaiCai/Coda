import Combine
import CoreGraphics
import Foundation
import SwiftUI
import UIKit

@MainActor
final class RecorderViewModel: ObservableObject {
    @Published var state: CardRecorderState
    @Published var config: CardDetectionConfig
    @Published var loadedTemplateCount: Int = 0
    @Published var referenceScreenshot: UIImage?
    @Published var lastTestSummary: String = ""

    let sharedStore: SharedStore
    let templateStore: CardTemplateStore
    let broadcastExtensionBundleID = "com.tutubinary.cardrecorder.broadcast"

    private var pollTimer: AnyCancellable?

    init(sharedStore: SharedStore = .shared, templateStore: CardTemplateStore = .shared) {
        self.sharedStore = sharedStore
        self.templateStore = templateStore
        self.state = sharedStore.loadState()
        self.config = sharedStore.loadConfig()
        self.loadedTemplateCount = templateStore.loadedCount()

        startPollingSharedState()
    }

    var isUsingAppGroup: Bool {
        sharedStore.isUsingAppGroup
    }

    private func startPollingSharedState() {
        pollTimer = Timer.publish(every: 0.5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.refreshFromSharedStore()
            }
    }

    func refreshFromSharedStore() {
        let latest = sharedStore.loadState()
        if latest != state {
            state = latest
        }
    }

    func saveConfig() {
        config.handRegion = config.handRegion.clamped
        config.player1Region = config.player1Region.clamped
        config.player2Region = config.player2Region.clamped
        sharedStore.saveConfig(config)
    }

    func resetRegionsToDefault() {
        let defaults = CardDetectionConfig.default
        config.handRegion = defaults.handRegion
        config.player1Region = defaults.player1Region
        config.player2Region = defaults.player2Region
        config.handTemplateBaseWidth = defaults.handTemplateBaseWidth
        config.playedTemplateBaseWidth = defaults.playedTemplateBaseWidth
        saveConfig()
    }

    // MARK: - Commands to Broadcast Extension

    func triggerInitializeHand() {
        sharedStore.sendCommand(.initializeHand)
        state.statusMessage = state.isBroadcastActive
            ? "已发送手牌识别指令…"
            : "录屏未开启：请先点击「开启屏幕录制」，或在下方用截图测试"
        sharedStore.saveState(state)
    }

    func toggleMonitoring() {
        state.isMonitoring.toggle()
        state.statusMessage = state.isMonitoring ? "已恢复识别" : "已暂停识别"
        sharedStore.saveState(state)
        sharedStore.sendCommand(state.isMonitoring ? .resume : .pause)
    }

    func startNewRound() {
        state.startNewRound()
        sharedStore.saveState(state)
        sharedStore.sendCommand(.resetRound)
    }

    func undoLastAction() {
        state.undoLastAction()
        sharedStore.saveState(state)
    }

    func adjustCard(_ rank: CardRank, delta: Int) {
        state.adjust(rank: rank, delta: delta)
        sharedStore.saveState(state)
    }

    // MARK: - Template Management

    func reloadTemplateCount() {
        loadedTemplateCount = templateStore.loadedCount()
    }

    func templateImage(for slot: CardTemplateSlot) -> UIImage? {
        guard let cg = templateStore.loadTemplate(for: slot) else { return nil }
        return UIImage(cgImage: cg)
    }

    func hasCustomTemplate(for slot: CardTemplateSlot) -> Bool {
        templateStore.hasCustomTemplate(for: slot)
    }

    func saveCroppedTemplate(from source: UIImage, region: NormalizedRegion, slot: CardTemplateSlot) throws {
        guard let cg = source.normalizedCGImage(),
              let cropped = GrayscaleImage.crop(cg, region: region) else {
            throw NSError(domain: "RecorderViewModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法裁剪选定区域"])
        }
        try templateStore.saveTemplate(cropped, for: slot)
        reloadTemplateCount()
    }

    func deleteCustomTemplate(for slot: CardTemplateSlot) {
        templateStore.deleteCustomTemplate(for: slot)
        reloadTemplateCount()
    }

    // MARK: - Local Screenshot Test (works without ReplayKit)

    func analyzeScreenshot(_ image: UIImage, asHandInit: Bool) {
        guard let cg = image.normalizedCGImage() else {
            lastTestSummary = "无法读取图片像素"
            return
        }
        let cfg = config
        let templates = templateStore.loadAllTemplates()
        let ratio = cfg.scaleRatio(forFrameWidth: cg.width, height: cg.height)

        Task.detached(priority: .userInitiated) { [weak self] in
            func runDetect(region: NormalizedRegion, isHand: Bool) -> [Int] {
                guard let crop = GrayscaleImage.crop(cg, region: region) else {
                    return CardRank.emptyCounts()
                }
                switch cfg.recognitionMode {
                case .templateMatching:
                    return CardDetectionEngine.findMatches(
                        in: crop,
                        templates: templates,
                        threshold: cfg.matchThreshold,
                        isHandCard: isHand,
                        scaleRatio: ratio,
                        config: cfg
                    )
                case .visionOCR:
                    return VisionTextCardDetector.findMatches(in: crop)
                }
            }

            if asHandInit {
                let hand = runDetect(region: cfg.handRegion, isHand: true)
                let summary = "手牌区识别(\(cfg.recognitionMode.shortTitle)): \(CardRank.formatPlayed(hand))"
                await MainActor.run {
                    guard let self else { return }
                    self.state.initializeWithHand(hand)
                    self.sharedStore.saveState(self.state)
                    self.lastTestSummary = summary
                }
            } else {
                let p1 = runDetect(region: cfg.player1Region, isHand: false)
                let p2 = runDetect(region: cfg.player2Region, isHand: false)
                let summary = "上家: \(CardRank.formatPlayed(p2)) | 下家: \(CardRank.formatPlayed(p1))"
                await MainActor.run {
                    guard let self else { return }
                    self.state.applyPlayedFrame(player1: p1, player2: p2)
                    self.sharedStore.saveState(self.state)
                    self.lastTestSummary = summary
                }
            }
        }
    }
}

extension UIImage {
    /// Draws the image upright into an RGBA `CGImage` so cropping respects EXIF orientation.
    func normalizedCGImage() -> CGImage? {
        if imageOrientation == .up, let cgImage {
            return cgImage
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let rendered = renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
        return rendered.cgImage
    }
}

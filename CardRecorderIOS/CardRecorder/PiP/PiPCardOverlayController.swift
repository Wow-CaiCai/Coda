import AVFoundation
import AVKit
import CoreMedia
import Foundation
import SwiftUI
import UIKit

/// Hosts an `AVSampleBufferDisplayLayer` backed by `AVPictureInPictureController` so the card counter
/// can float above 欢乐斗地主 on iOS (replacing Android's `TYPE_APPLICATION_OVERLAY`).
@MainActor
final class PiPCardOverlayController: NSObject, ObservableObject {
    @Published private(set) var isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported()
    @Published private(set) var isPiPActive = false
    @Published private(set) var statusNote: String = ""

    let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var lastRenderedState: CardRecorderState = CardRecorderState()

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 1.0).cgColor
        setupAudioSession()
        setupPiPController()
    }

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            statusNote = "音频会话配置失败：\(error.localizedDescription)"
        }
    }

    private func setupPiPController() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            isPiPSupported = false
            statusNote = "当前设备不支持画中画悬浮窗"
            return
        }
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = controller
        isPiPSupported = true
    }

    func update(state: CardRecorderState) {
        lastRenderedState = state
        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        if let sampleBuffer = PiPBoardRenderer.makeSampleBuffer(from: state) {
            displayLayer.enqueue(sampleBuffer)
        }
    }

    func togglePiP() {
        guard let controller = pipController else {
            setupPiPController()
            return
        }
        update(state: lastRenderedState)
        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            controller.startPictureInPicture()
        }
    }
}

extension PiPCardOverlayController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = true
            self.statusNote = "画中画悬浮窗已开启"
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = false
            self.statusNote = ""
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor in
            self.isPiPActive = false
            self.statusNote = "开启悬浮窗失败：\(error.localizedDescription)"
        }
    }
}

extension PiPCardOverlayController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        // Card counter refreshes continuously; play/pause toggles broadcast monitoring.
        SharedStore.shared.sendCommand(playing ? .resume : .pause)
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        Task { @MainActor in
            self.update(state: self.lastRenderedState)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        // Double-tap / skip triggers a fresh hand scan!
        SharedStore.shared.sendCommand(.initializeHand)
        completionHandler()
    }
}

/// Embeds the `AVSampleBufferDisplayLayer` in SwiftUI so PiP has an active inline preview source.
struct PiPPreviewLayerView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> LayerHostView {
        let view = LayerHostView()
        view.attach(displayLayer)
        return view
    }

    func updateUIView(_ uiView: LayerHostView, context: Context) {
        uiView.attach(displayLayer)
    }

    final class LayerHostView: UIView {
        private weak var hostedLayer: AVSampleBufferDisplayLayer?

        func attach(_ layer: AVSampleBufferDisplayLayer) {
            if hostedLayer !== layer {
                hostedLayer?.removeFromSuperlayer()
                self.layer.addSublayer(layer)
                hostedLayer = layer
            }
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            hostedLayer?.frame = bounds
        }
    }
}

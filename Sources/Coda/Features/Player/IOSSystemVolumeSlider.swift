#if os(iOS)
import AVFAudio
import MediaPlayer
import SwiftUI

/// Reference-counted gate that lets the native iOS system volume HUD appear
/// whenever the in-app volume bar is obscured (e.g., behind the equalizer sheet).
@MainActor
final class IOSSystemVolumeHUDCoordinator: ObservableObject {
    static let shared = IOSSystemVolumeHUDCoordinator()
    @Published private(set) var passthroughCount = 0

    var isPassthroughActive: Bool { passthroughCount > 0 }

    func beginPassthrough() {
        passthroughCount += 1
    }

    func endPassthrough() {
        passthroughCount = max(0, passthroughCount - 1)
    }
}

/// Native volume interaction with the player's existing compact artwork.
struct IOSSystemVolumeSlider: View {
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var showsLevelIcon = false
    var yieldsSystemHUD = false
    @StateObject private var volume = SystemVolume()
    @ObservedObject private var hudCoordinator = IOSSystemVolumeHUDCoordinator.shared

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            SystemVolumeBridge(
                trackHeight: trackHeight,
                yieldsSystemHUD: yieldsSystemHUD || hudCoordinator.isPassthroughActive
            )
            .frame(maxWidth: .infinity)
            .layoutPriority(1)
            if showsLevelIcon {
                PlayerVolumeIcon(volume: volume.fraction)
            }
        }
    }

    /// Observation only drives the adjacent icon. MPVolumeView owns the slider's
    /// value, accessibility adjustments and complete touch sequence.
    private final class SystemVolume: ObservableObject {
        @Published private(set) var fraction = Double(AVAudioSession.sharedInstance().outputVolume)
        private var observation: NSKeyValueObservation?

        init() {
            observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) {
                [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in
                    self?.fraction = Double(AVAudioSession.sharedInstance().outputVolume)
                }
            }
        }
    }

    private struct SystemVolumeBridge: UIViewRepresentable {
        let trackHeight: CGFloat
        let yieldsSystemHUD: Bool

        func makeUIView(context: Context) -> CompactVolumeView {
            let view = CompactVolumeView(trackHeight: trackHeight)
            view.setYieldsSystemHUD(yieldsSystemHUD)
            return view
        }

        func updateUIView(_ view: CompactVolumeView, context: Context) {
            view.setYieldsSystemHUD(yieldsSystemHUD)
            view.applyStyle(trackHeight: trackHeight)
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: CompactVolumeView,
                         context: Context) -> CGSize? {
            CGSize(width: proposal.width ?? 200, height: proposal.height ?? 44)
        }
    }

    /// MPVolumeView keeps the native slider, touch sequence and VoiceOver; the rail
    /// is drawn here like `PlayerSliderRail`. UIKit's own track images run to the
    /// hidden thumb's centre, which left a stub at volume 0 and squashed the rounded
    /// caps at low volume, so they are transparent and the slider is widened by half
    /// a thumb on each side to put the thumb centre at `value * width`.
    private final class CompactVolumeView: MPVolumeView {
        private static let thumbInset: CGFloat = 3
        private static var thumbWidth: CGFloat {
            NowPlayingSliderStyle.draggingThumbDiameter + thumbInset * 2
        }

        private let rail = UIView()
        private let trackLayer = CALayer()
        private let fillLayer = CALayer()
        private var trackHeight: CGFloat
        private var styledTrackHeight: CGFloat?
        private weak var trackedSlider: UISlider?
        private var volumeObservation: NSKeyValueObservation?
        private var lastSliderChange = Date.distantPast
        private var isTrackingSlider = false

        init(trackHeight: CGFloat) {
            self.trackHeight = trackHeight
            super.init(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
            backgroundColor = .clear
            showsRouteButton = false
            showsVolumeSlider = true
            rail.isUserInteractionEnabled = false
            rail.backgroundColor = .clear
            trackLayer.backgroundColor = UIColor.white
                .withAlphaComponent(NowPlayingSliderStyle.trackOpacity).cgColor
            fillLayer.backgroundColor = UIColor.white.cgColor
            rail.layer.addSublayer(trackLayer)
            rail.layer.addSublayer(fillLayer)
            addSubview(rail)
            hideRouteLabels()
            applyStyle(trackHeight: trackHeight)
            volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) {
                [weak self] _, _ in
                DispatchQueue.main.async { self?.updateRail(animated: true) }
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didAddSubview(_ subview: UIView) {
            super.didAddSubview(subview)
            if subview is UILabel {
                subview.isHidden = true
                subview.alpha = 0
            }
        }

        override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect {
            bounds.insetBy(dx: -Self.thumbWidth / 2, dy: 0)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            sendSubviewToBack(rail)
            rail.frame = bounds
            hideRouteLabels()
            if let slider = volumeSlider, slider !== trackedSlider {
                trackedSlider = slider
                slider.addTarget(self, action: #selector(sliderValueChanged), for: .valueChanged)
                slider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
                slider.addTarget(self, action: #selector(sliderTouchEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])
                slider.accessibilityLabel = "音量"
            }
            updateRail(animated: false)
        }

        func setYieldsSystemHUD(_ yields: Bool) {
            let shouldShowSlider = !yields
            guard showsVolumeSlider != shouldShowSlider else { return }
            showsVolumeSlider = shouldShowSlider
            if shouldShowSlider {
                styledTrackHeight = nil
                applyStyle(trackHeight: trackHeight)
            }
            hideRouteLabels()
            updateRail(animated: false)
        }

        func applyStyle(trackHeight: CGFloat) {
            let height = max(1, trackHeight)
            guard styledTrackHeight != height else { return }
            styledTrackHeight = height
            self.trackHeight = height
            let clearTrack = Self.clearTrackImage()
            let thumb = Self.thumbImage(visible: true)
            let hiddenThumb = Self.thumbImage(visible: false)
            for state: UIControl.State in [.normal, .highlighted, .disabled] {
                setMinimumVolumeSliderImage(clearTrack, for: state)
                setMaximumVolumeSliderImage(clearTrack, for: state)
                setVolumeThumbImage(state == .highlighted ? thumb : hiddenThumb, for: state)
            }
            // Keep VoiceOver on the native adjustable control.
            volumeSlider?.accessibilityLabel = "音量"
            setNeedsLayout()
        }

        private func hideRouteLabels() {
            for subview in subviews where subview is UILabel {
                subview.isHidden = true
                subview.alpha = 0
            }
        }

        private var volumeSlider: UISlider? {
            subviews.compactMap { $0 as? UISlider }.first
        }

        @objc private func sliderValueChanged() {
            lastSliderChange = Date()
            updateRail(animated: false)
        }

        @objc private func sliderTouchDown() {
            isTrackingSlider = true
            updateRail(animated: true)
        }

        @objc private func sliderTouchEnded() {
            isTrackingSlider = false
            updateRail(animated: true)
        }

        private func updateRail(animated: Bool = false) {
            let width = bounds.width
            let baseHeight = min(trackHeight, bounds.height)
            let height = isTrackingSlider ? min(baseHeight + 2.5, bounds.height) : baseHeight
            let y = (bounds.height - height) / 2
            // While dragging (and briefly after, until the session catches up) the
            // slider leads the system volume; otherwise follow the session so
            // hardware buttons and Control Center stay in sync.
            let value: Float
            if let slider = volumeSlider,
               slider.isTracking || Date().timeIntervalSince(lastSliderChange) < 0.5 {
                let span = slider.maximumValue - slider.minimumValue
                value = span > 0 ? (slider.value - slider.minimumValue) / span : 0
            } else {
                value = AVAudioSession.sharedInstance().outputVolume
            }
            let fraction = CGFloat(value.isFinite ? min(max(value, 0), 1) : 0)
            let filled = fillEnd(fraction: fraction, width: width)
            let shouldAnimate = animated && width > 0 && !UIAccessibility.isReduceMotionEnabled
            CATransaction.begin()
            if shouldAnimate {
                CATransaction.setDisableActions(false)
                CATransaction.setAnimationDuration(0.18)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            } else {
                CATransaction.setDisableActions(true)
            }
            trackLayer.frame = CGRect(x: 0, y: y, width: width, height: height)
            trackLayer.cornerRadius = height / 2
            fillLayer.frame = CGRect(x: 0, y: y, width: filled, height: height)
            fillLayer.cornerRadius = min(filled, height) / 2
            fillLayer.opacity = (fraction <= 0 || filled <= 0) ? 0 : 1
            CATransaction.commit()
        }

        /// Ends the fill under the native thumb's centre, which the widened slider
        /// rect places at `fraction * width`; falls back to that when unavailable.
        private func fillEnd(fraction: CGFloat, width: CGFloat) -> CGFloat {
            guard let slider = volumeSlider, slider.bounds.width > 0 else { return width * fraction }
            let span = slider.maximumValue - slider.minimumValue
            let value = slider.minimumValue + Float(fraction) * span
            let thumb = slider.thumbRect(forBounds: slider.bounds,
                                         trackRect: slider.trackRect(forBounds: slider.bounds),
                                         value: value)
            let centre = slider.convert(CGPoint(x: thumb.midX, y: thumb.midY), to: self).x
            return min(max(centre, 0), width)
        }

        private static func clearTrackImage() -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 3, height: 1)).image { _ in }
                .resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 1, bottom: 0, right: 1))
        }

        private static func thumbImage(visible: Bool) -> UIImage {
            let diameter = NowPlayingSliderStyle.draggingThumbDiameter
            let inset = thumbInset
            let size = CGSize(width: diameter + inset * 2, height: diameter + inset * 2)
            return UIGraphicsImageRenderer(size: size).image { renderer in
                guard visible else { return }
                renderer.cgContext.setShadow(
                    offset: CGSize(width: 0, height: NowPlayingSliderStyle.thumbShadowOffset),
                    blur: NowPlayingSliderStyle.thumbShadowRadius,
                    color: UIColor.black.withAlphaComponent(NowPlayingSliderStyle.thumbShadowOpacity).cgColor)
                UIColor.white.setFill()
                UIBezierPath(ovalIn: CGRect(x: inset, y: inset, width: diameter, height: diameter)).fill()
            }
        }
    }
}
#endif

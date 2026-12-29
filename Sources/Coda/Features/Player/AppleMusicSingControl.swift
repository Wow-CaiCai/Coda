import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Reserves the 44×44 horizontal slot beside Romaji / Translation buttons when the
/// Sing control is enabled in Labs, without making `NowPlayingView` observe high-frequency
/// slider updates.
struct SingControlLayoutSpacer: View {
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        if settings.vocalSeparationEnabled {
            Color.clear
                .frame(width: 44, height: 44)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Apple Music Sing-style microphone button and unified upward-expanding vertical vocal slider.
///
/// - Uses Apple's tilted handheld stage microphone (`music.mic`) with sparkle accents.
/// - Clean translucent/solid Apple Music aesthetic (zero frosted glass / `.ultraThinMaterial`).
/// - Dimensions: `38 × 114 pt` capsule (matching the `38 pt` circular background of adjacent
///   Translation / Romaji buttons) with a `3 pt` bottom inset so all controls share one baseline.
/// - Single persistent capsule morphs smoothly in height (`38 ↔ 114 pt`) around the same
///   microphone glyph so closing Sing mode retracts straight down without squishing or ghosting.
/// - When `controlsCollapsed` is `true` (portrait/landscape lyrics auto-hide):
///   - If Sing mode is ON: glides smoothly down to dock at the bottom-right corner above the
///     safe area, staying visible and draggable without waking up the playback controls.
///   - If Sing mode exits while docked: retracts cleanly and dissolves in place.
struct AppleMusicSingControl: View {
    /// Whether the surrounding lyrics playback controls are currently auto-collapsed.
    var controlsCollapsed: Bool = false
    /// Vertical offset when controls are expanded (typically `-portraitControlsHeight`), or `0` in split view.
    var expandedOffsetY: CGFloat = 0
    /// Vertical offset when docked at the bottom while controls are auto-collapsed.
    var dockedOffsetY: CGFloat = -8
    /// Optional animation matching `NowPlayingView`'s controls show/hide transition.
    var controlsAnimation: Animation? = nil
    /// Reports active slider drag only when controls are expanded so auto-hide pauses while dragging.
    var onInteractionActiveChange: ((Bool) -> Void)? = nil
    /// Navigates to Settings → Labs so the user can download or import the vocal-separation model.
    var onOpenLabsSettings: (() -> Void)? = nil

    private enum SingAlertKind {
        case modelRequired
        case memoryWarning
        case trackNotCached

        var title: String {
            switch self {
            case .modelRequired:
                return String(localized: "需要导入人声分离模型")
            case .memoryWarning:
                return String(localized: "开启实时人声分离")
            case .trackNotCached:
                return String(localized: "暂不可用")
            }
        }
    }

    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var controller = SingModeController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var lastBoundaryHit: Int = 0 // -1 = bottom (0%), 1 = top (100%), 0 = middle
    @State private var preparingRotation: Double = 0
    @State private var micWiggleAngle: Double = 0
    @State private var sparklePulse: Bool = false
    @State private var micMotionTask: Task<Void, Never>?
    @State private var exitedWhileDocked: Bool = false
    @State private var activeAlert: SingAlertKind?

    private let buttonSize: CGFloat = 44
    /// Visual bottom inset matching `iPadPanelButton`'s `Circle().padding(3)` baseline.
    private let visualBottomInset: CGFloat = 3
    /// Exact match to adjacent `38 pt` circular buttons (`44 - 3*2`).
    private let capsuleWidth: CGFloat = 38
    private let capsuleHeight: CGFloat = 114

    var body: some View {
        if settings.vocalSeparationEnabled {
            singControlBody
        }
    }

    private var singControlBody: some View {
        let isExpanded = controller.isSliderVisible
        let staysDockedAtBottom = controlsCollapsed && isExpanded
        let hiddenWithControls = controlsCollapsed && !isExpanded
        let containerOffsetY: CGFloat = {
            if staysDockedAtBottom { return dockedOffsetY }
            if hiddenWithControls {
                return exitedWhileDocked ? dockedOffsetY + 8 : 64
            }
            return expandedOffsetY
        }()
        let containerScale: CGFloat = hiddenWithControls
            ? (exitedWhileDocked ? 0.94 : 0.82)
            : 1.0

        return ZStack(alignment: .bottom) {
            morphingCapsuleVisual(isExpanded: isExpanded)
                .allowsHitTesting(false)

            if isExpanded {
                expandedSliderHitLayer
            } else {
                collapsedButtonHitLayer
            }
        }
        .frame(width: buttonSize, height: buttonSize, alignment: .bottom)
        .offset(y: containerOffsetY)
        .scaleEffect(containerScale)
        .opacity(hiddenWithControls ? 0 : 1)
        .allowsHitTesting(!hiddenWithControls)
        .accessibilityHidden(hiddenWithControls)
        .animation(
            reduceMotion
                ? nil
                : (isExpanded
                    ? .spring(response: 0.34, dampingFraction: 0.78)
                    : .spring(response: 0.26, dampingFraction: 0.94)),
            value: isExpanded
        )
        .animation(controlsAnimation, value: controlsCollapsed)
        .onChange(of: controlsCollapsed) { collapsed in
            if !collapsed, exitedWhileDocked {
                exitedWhileDocked = false
            }
        }
        .onChange(of: isExpanded) { expanded in
            if expanded {
                if exitedWhileDocked { exitedWhileDocked = false }
            } else if controlsCollapsed, !exitedWhileDocked {
                exitedWhileDocked = true
            }
        }
        .alert(
            activeAlert?.title ?? "",
            isPresented: Binding(
                get: { activeAlert != nil },
                set: { if !$0 { activeAlert = nil } }
            ),
            presenting: activeAlert
        ) { kind in
            switch kind {
            case .modelRequired:
                Button("去导入模型") {
                    onOpenLabsSettings?()
                }
                Button("取消", role: .cancel) {}

            case .memoryWarning:
                Button("开启") {
                    activateSingMode()
                }
                Button("取消") {}
                Button("不再提示") {
                    SettingsManager.shared.vocalSeparationMemoryWarningDismissed = true
                    activateSingMode()
                }

            case .trackNotCached:
                Button("好", role: .cancel) {}
            }
        } message: { kind in
            switch kind {
            case .modelRequired:
                Text("使用人声分离需要先导入模型。开启该功能会增加运行内存占用，关闭 K 歌后将自动释放。")
            case .memoryWarning:
                Text("开启人声分离会加载本地模型并增加运行内存占用，关闭 K 歌后将自动释放。")
            case .trackNotCached:
                Text("仅支持已下载或已缓存歌曲")
            }
        }
        .tint(.primary)
    }

    // MARK: - Persistent Morphing Capsule Visual (38 × 38 ↔ 38 × 114)

    private func morphingCapsuleVisual(isExpanded: Bool) -> some View {
        let isAvailable = controller.isModelReady && controller.isCurrentTrackCached
        let isDragging = controller.isDraggingSlider
        let fillFraction = CGFloat(min(max(controller.sliderValue, 0), 1))
        let currentHeight = isExpanded ? capsuleHeight : capsuleWidth
        let fillHeight = isExpanded ? (capsuleHeight * fillFraction) : 0
        let micOnWhite = isExpanded && fillFraction > 0.18
        let micColor: Color = isExpanded
            ? (micOnWhite ? Color.black.opacity(0.86) : Color.white)
            : Color.white.opacity(isAvailable ? 0.72 : 0.28)
        let micScale: CGFloat = isExpanded
            ? (isDragging ? (0.94 + 0.12 * fillFraction) : (sparklePulse ? 1.06 : 1.0))
            : 1.0

        return ZStack(alignment: .bottom) {
            // Clean translucent Apple Music track (no frosted glass / no blur)
            Capsule()
                .fill(.white.opacity(isExpanded ? 0.24 : 0))

            // Solid pure white vocal-level fill rising from bottom
            Rectangle()
                .fill(Color.white)
                .frame(width: capsuleWidth, height: max(0, fillHeight))
                .opacity(isExpanded ? 1 : 0)

            // Persistent Apple Music Sing microphone icon centered in the bottom 38×38 circle
            ZStack {
                if isExpanded && controller.status == .preparing {
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(
                            micOnWhite ? Color.black.opacity(0.32) : Color.white.opacity(0.65),
                            style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
                        )
                        .frame(width: 28, height: 28)
                        .rotationEffect(.degrees(preparingRotation))
                        .onAppear {
                            preparingRotation = 0
                            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                                preparingRotation = 360
                            }
                        }
                        .onDisappear {
                            preparingRotation = 0
                        }
                }

                singAnimatedGlyph(
                    sparkleScale: isExpanded
                        ? (sparklePulse ? 1.15 : (0.92 + 0.18 * (1.0 - fillFraction)))
                        : 1.0
                )
                .foregroundStyle(micColor)
                .scaleEffect(micScale)
                .rotationEffect(.degrees(isExpanded ? micWiggleAngle : 0))
            }
            .frame(width: capsuleWidth, height: capsuleWidth)
        }
        .frame(width: capsuleWidth, height: currentHeight)
        .clipShape(Capsule())
        .scaleEffect(
            x: isExpanded && isDragging && !reduceMotion ? 1.08 : 1.0,
            y: isExpanded && isDragging && !reduceMotion ? 1.02 : 1.0,
            anchor: .bottom
        )
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.74), value: isDragging)
        .padding(.bottom, visualBottomInset)
    }

    // MARK: - Interactive Hit Layers (iOS 16 Finger-Safe)

    private var collapsedButtonHitLayer: some View {
        let isModelReady = controller.isModelReady
        let isCached = controller.isCurrentTrackCached

        return Button {
            triggerLightHaptic()
            handleCollapsedMicTap()
            if !controlsCollapsed {
                onInteractionActiveChange?(false)
            }
        } label: {
            Color.clear
                .frame(width: buttonSize, height: buttonSize)
                // Required on iOS 16 so finger touches hit the full circular button area.
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("人声调节")
        .accessibilityValue(!isModelReady ? "未导入模型" : (isCached ? "已关闭" : "未缓存不可用"))
        .accessibilityHint(!isModelReady ? "点按查看导入人声分离模型提示" : (isCached ? "点按开启唱歌模式并展开人声音量条" : "仅支持已下载或已缓存歌曲"))
        .accessibilityIdentifier("appleMusicSingButton")
    }

    private func handleCollapsedMicTap() {
        guard controller.isModelReady else {
            activeAlert = .modelRequired
            return
        }
        guard controller.isCurrentTrackCached else {
            activeAlert = .trackNotCached
            return
        }
        if !controller.isSingModeEnabled && !SettingsManager.shared.vocalSeparationMemoryWarningDismissed {
            activeAlert = .memoryWarning
            return
        }
        activateSingMode()
    }

    private func activateSingMode() {
        controller.toggleSingMode()
        playOpenMicMotion()
    }

    private var expandedSliderHitLayer: some View {
        Color.clear
            .frame(width: buttonSize, height: capsuleHeight)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let moved = hypot(value.translation.width, value.translation.height)
                        let isInBottomMicZone = value.startLocation.y >= capsuleHeight - capsuleWidth
                        if isInBottomMicZone && moved < 6 && !controller.isDraggingSlider {
                            return
                        }
                        if !controller.isDraggingSlider {
                            controller.isDraggingSlider = true
                            // When docked with controls already collapsed, keep controls collapsed!
                            if !controlsCollapsed {
                                onInteractionActiveChange?(true)
                            }
                        }
                        let normalized = 1.0 - Double(value.location.y / capsuleHeight)
                        let clamped = min(max(normalized, 0), 1)
                        controller.sliderValue = clamped
                        checkBoundaryHaptic(for: clamped)
                    }
                    .onEnded { value in
                        let moved = hypot(value.translation.width, value.translation.height)
                        let isTapOnWrappedMic = value.startLocation.y >= capsuleHeight - capsuleWidth
                            && moved < 8
                            && !controller.isDraggingSlider
                        let wasDragging = controller.isDraggingSlider
                        controller.isDraggingSlider = false
                        lastBoundaryHit = 0
                        if wasDragging && !controlsCollapsed {
                            onInteractionActiveChange?(false)
                        }

                        if isTapOnWrappedMic || controller.sliderValue >= 0.96 {
                            if controlsCollapsed {
                                exitedWhileDocked = true
                            }
                            triggerExitHaptic()
                            controller.exitSingModeFromMaxSlider()
                            if !controlsCollapsed {
                                onInteractionActiveChange?(false)
                            }
                        }
                    }
            )
            .padding(.bottom, visualBottomInset)
            .trackpadScrollAdjust { delta in
                // Clamp just under the drag-to-exit threshold so scrolling never
                // accidentally dismisses Sing mode while fine-tuning vocals.
                let next = min(0.95, max(0, controller.sliderValue + Double(delta)))
                controller.sliderValue = next
                return true
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("人声音量")
            .accessibilityValue("\(Int((controller.sliderValue * 100).rounded()))%")
            .accessibilityHint("上下拖动调节人声音量，拉到最顶或轻点底部麦克风退出唱歌模式")
            .accessibilityAddTraits([.isSelected])
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    let next = min(1.0, controller.sliderValue + 0.15)
                    if next >= 0.96 {
                        if controlsCollapsed { exitedWhileDocked = true }
                        controller.exitSingModeFromMaxSlider()
                    } else {
                        controller.sliderValue = next
                    }
                case .decrement:
                    controller.sliderValue = max(0.0, controller.sliderValue - 0.15)
                @unknown default:
                    break
                }
            }
            .accessibilityIdentifier("appleMusicSingSlider")
    }

    // MARK: - Apple Music Sing Custom Vector Mic + Sparkles

    private func singAnimatedGlyph(sparkleScale: CGFloat) -> some View {
        appleMusicSingGlyph(sparkleScale: sparkleScale)
    }

    private func appleMusicSingGlyph(sparkleScale: CGFloat) -> some View {
        let iconSize: CGFloat = 24
        let unit = iconSize / 100.0

        return ZStack {
            // Solid split-grille microphone head (upper & lower hemispheres)
            SingMicHeadShape()
                .fill()

            // Hollow tapered microphone handle + bottom plug tail
            SingMicHandleShape()
                .stroke(
                    style: StrokeStyle(
                        lineWidth: 5.2 * unit,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )

            // Top-left sparkle
            SingSparkleShape()
                .fill()
                .frame(width: 23.0 * unit, height: 23.0 * unit)
                .scaleEffect(sparkleScale)
                .position(x: 27.0 * unit, y: 30.0 * unit)

            // Bottom-right large sparkle
            SingSparkleShape()
                .fill()
                .frame(width: 27.0 * unit, height: 27.0 * unit)
                .scaleEffect(sparkleScale)
                .position(x: 73.5 * unit, y: 59.0 * unit)

            // Bottom small sparkle
            SingSparkleShape()
                .fill()
                .frame(width: 18.0 * unit, height: 18.0 * unit)
                .scaleEffect(sparkleScale)
                .position(x: 46.5 * unit, y: 78.5 * unit)
        }
        .frame(width: iconSize, height: iconSize)
    }

    // MARK: - Micro-Animation & Haptics (iOS 16+ Compatible)

    private func playOpenMicMotion() {
        guard !reduceMotion else { return }
        micMotionTask?.cancel()
        withAnimation(.spring(response: 0.24, dampingFraction: 0.45)) {
            micWiggleAngle = -14
            sparklePulse = true
        }
        micMotionTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.55)) {
                micWiggleAngle = 0
                sparklePulse = false
            }
        }
    }

    private func checkBoundaryHaptic(for value: Double) {
        if value <= 0.005 {
            if lastBoundaryHit != -1 {
                lastBoundaryHit = -1
                triggerBoundaryHaptic()
            }
        } else if value >= 0.96 {
            if lastBoundaryHit != 1 {
                lastBoundaryHit = 1
                triggerExitHaptic()
            }
        } else {
            lastBoundaryHit = 0
        }
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        #endif
    }

    private func triggerBoundaryHaptic() {
        #if os(iOS)
        let generator = UIImpactFeedbackGenerator(style: .rigid)
        generator.impactOccurred(intensity: 0.7)
        #endif
    }

    private func triggerExitHaptic() {
        #if os(iOS)
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred(intensity: 0.85)
        #endif
    }
}

// MARK: - Custom Vector Shapes for Apple Music Sing Glyph

private struct SingMicHeadShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 100.0
        let center = CGPoint(x: 0, y: -20.0 * s)
        let radius = 14.5 * s

        var path = Path()
        // Upper grille hemisphere
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(189.93),
            endAngle: .degrees(350.07),
            clockwise: false
        )
        path.closeSubpath()

        // Lower grille hemisphere
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(7.93),
            endAngle: .degrees(172.07),
            clockwise: false
        )
        path.closeSubpath()

        let transform = CGAffineTransform(
            translationX: rect.minX + 48.5 * s,
            y: rect.minY + 48.5 * s
        ).rotated(by: .pi / 4)
        return path.applying(transform)
    }
}

private struct SingMicHandleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 100.0

        var path = Path()
        // Hollow tapered handle
        path.move(to: CGPoint(x: -6.8 * s, y: -7.5 * s))
        path.addLine(to: CGPoint(x: -4.8 * s, y: 27.0 * s))
        path.addArc(
            center: CGPoint(x: 0, y: 27.0 * s),
            radius: 4.8 * s,
            startAngle: .degrees(180),
            endAngle: .degrees(0),
            clockwise: true
        )
        path.addLine(to: CGPoint(x: 6.8 * s, y: -7.5 * s))
        path.closeSubpath()

        // Bottom plug / cable tail
        path.move(to: CGPoint(x: 0, y: 32.5 * s))
        path.addLine(to: CGPoint(x: 0, y: 39.0 * s))

        let transform = CGAffineTransform(
            translationX: rect.minX + 48.5 * s,
            y: rect.minY + 48.5 * s
        ).rotated(by: .pi / 4)
        return path.applying(transform)
    }
}

private struct SingSparkleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.midY), control: center)
        path.addQuadCurve(to: CGPoint(x: rect.midX, y: rect.maxY), control: center)
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.midY), control: center)
        path.addQuadCurve(to: CGPoint(x: rect.midX, y: rect.minY), control: center)
        path.closeSubpath()
        return path
    }
}

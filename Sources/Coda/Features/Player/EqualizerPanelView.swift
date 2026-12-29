import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Entry button placed in the Now Playing footer when the experimental
/// equalizer switch is enabled. Opens as a translucent liquid-glass bottom sheet
/// on iOS and a popover on macOS.
struct NowPlayingEqualizerButton: View {
    @ObservedObject private var store = EqualizerStore.shared
    @State private var isPresented = false

    private var isActive: Bool {
        store.isEnabled && store.hasAnyEffectConfigured
    }

    var body: some View {
        Button {
            isPresented = true
        } label: {
            EqualizerSliderGlyph(filled: isActive)
                .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.65))
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("音效均衡器")
        .accessibilityValue(store.isEnabled ? store.activePresetName : "已关闭")
        .accessibilityIdentifier("nowPlayingEqualizerButton")
        #if os(iOS)
        .modifier(EqualizerSheetPresentation(isPresented: $isPresented))
        #else
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            EqualizerPanelView()
                .frame(width: 380)
        }
        #endif
    }
}

#if os(macOS)
/// Monochrome pill equalizer entry for the desktop floating player bar,
/// matching `AppleMusicPillIconButton`'s geometry, hover highlight, and active state.
struct PlayerBarEqualizerButton: View {
    @ObservedObject private var store = EqualizerStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented = false
    @State private var hovering = false

    private var isActive: Bool {
        store.isEnabled && store.hasAnyEffectConfigured
    }

    var body: some View {
        let highlighted = isActive || isPresented
        Button {
            isPresented.toggle()
        } label: {
            EqualizerSliderGlyph(filled: isActive, height: 18)
                .foregroundStyle(Color.primary.opacity(highlighted ? 1 : 0.85))
                .frame(width: 30, height: 30)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(
                            highlighted ? 0.14 : (hovering ? 0.07 : 0)
                        ))
                }
                .frame(width: 32, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .onHover { hovering = $0 }
        .help("音效均衡器")
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: highlighted)
        .accessibilityLabel("音效均衡器")
        .accessibilityValue(store.isEnabled ? store.activePresetName : "已关闭")
        .accessibilityIdentifier("playerBarEqualizerButton")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            EqualizerPanelView()
                .frame(width: 380)
        }
    }
}
#endif

#if os(iOS)
private struct EqualizerSheetPresentation: ViewModifier {
    @Binding var isPresented: Bool

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if isPad {
            content
                .background(IPadEqualizerFormSheetPresenter(isPresented: $isPresented))
        } else {
            content
                .sheet(isPresented: $isPresented) {
                    EqualizerPanelView()
                        .modifier(EqualizerGlassSheetModifier())
                        .presentationDetents([.fraction(0.82), .large])
                        .presentationDragIndicator(.hidden)
                }
        }
    }
}

private struct EqualizerGlassSheetModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else if #available(iOS 16.4, *) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .presentationBackground(.ultraThinMaterial)
        } else {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(.ultraThinMaterial)
        }
    }
}

private struct IPadEqualizerSheetBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(.ultraThinMaterial)
        }
    }
}

/// Presents the equalizer as a UIKit `.formSheet` on iPad so `preferredContentSize`
/// controls the exact card height on iPadOS 16–26 (avoiding `pageSheet` stretching
/// to full portrait height while still fitting the reverb controls on one screen).
private struct IPadEqualizerFormSheetPresenter: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    @Environment(\.self) private var environment

    func makeCoordinator() -> Coordinator {
        Coordinator(isPresented: $isPresented)
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        return controller
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        context.coordinator.isPresented = $isPresented
        context.coordinator.sync(presenter: uiViewController,
                                 shouldPresent: isPresented,
                                 environment: environment)
    }

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        coordinator.dismissIfNeeded()
    }

    @MainActor
    final class Coordinator: NSObject, UIAdaptivePresentationControllerDelegate {
        var isPresented: Binding<Bool>
        private weak var presentedHost: UIHostingController<AnyView>?
        private static let sheetWidth: CGFloat = 620

        init(isPresented: Binding<Bool>) {
            self.isPresented = isPresented
        }

        func dismissIfNeeded() {
            guard let host = presentedHost else { return }
            presentedHost = nil
            host.presentationController?.delegate = nil
            if host.presentingViewController != nil {
                host.dismiss(animated: false)
            }
        }

        private static func estimatedHeight() -> CGFloat {
            let store = EqualizerStore.shared
            let base: CGFloat = store.mode == .threeBand ? 640 : 620
            return store.reverbPreset == .off ? base : base + 45
        }

        func sync(presenter: UIViewController, shouldPresent: Bool, environment: EnvironmentValues) {
            if shouldPresent {
                if let host = presentedHost {
                    host.rootView = makeRootView(environment: environment)
                    return
                }
                guard presenter.view.window != nil else { return }
                var topPresenter = presenter
                while let next = topPresenter.presentedViewController, !next.isBeingDismissed {
                    topPresenter = next
                }

                let host = UIHostingController(rootView: makeRootView(environment: environment))
                host.modalPresentationStyle = .formSheet
                host.view.backgroundColor = .clear
                host.view.tintColor = UIColor(Theme.accent)
                host.preferredContentSize = CGSize(width: Self.sheetWidth, height: Self.estimatedHeight())
                host.presentationController?.delegate = self
                presentedHost = host
                topPresenter.present(host, animated: true)
            } else if let host = presentedHost, !host.isBeingDismissed {
                presentedHost = nil
                host.dismiss(animated: true)
            }
        }

        private func makeRootView(environment: EnvironmentValues) -> AnyView {
            AnyView(
                EqualizerPanelView(onMeasuredContentHeight: { [weak self] height in
                    self?.updatePreferredHeight(height)
                })
                .modifier(IPadEqualizerSheetBackgroundModifier())
                .environment(\.self, environment)
                .tint(Theme.accent)
                .accentColor(Theme.accent)
            )
        }

        func updatePreferredHeight(_ height: CGFloat) {
            guard let host = presentedHost else { return }
            let target = ceil(height)
            guard abs(host.preferredContentSize.height - target) > 1 else { return }
            host.preferredContentSize = CGSize(width: Self.sheetWidth, height: target)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            presentedHost = nil
            if isPresented.wrappedValue {
                isPresented.wrappedValue = false
            }
        }
    }
}

private struct EqualizerContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}
#endif

/// Three vertical equalizer sliders matching `slider.vertical.3`: hollow
/// circles when inactive, solid filled circles matched to the hollow ring's
/// outer visual diameter when active.
private struct EqualizerSliderGlyph: View {
    let filled: Bool
    var height: CGFloat = 22

    private static let knobYFractions: [CGFloat] = [0.62, 0.34, 0.68]

    var body: some View {
        let scale = height / 22
        let lineWidth: CGFloat = 1.65 * scale
        let radius: CGFloat = 2.3 * scale
        let outerDiameter = (radius + lineWidth * 0.5) * 2
        let knobDiameter = filled ? outerDiameter : radius * 2
        let edgeInset: CGFloat = 1.5 * scale
        let knobGap: CGFloat = 0.6 * scale
        HStack(spacing: 1.2 * scale) {
            ForEach(0..<3, id: \.self) { index in
                let cy = height * Self.knobYFractions[index]
                let upperEnd = max(0, cy - radius - knobGap)
                let lowerStart = min(height, cy + radius + knobGap)
                ZStack(alignment: .top) {
                    if upperEnd > edgeInset {
                        Capsule()
                            .frame(width: lineWidth, height: max(0, upperEnd - edgeInset))
                            .offset(y: edgeInset)
                    }
                    if height - lowerStart > edgeInset {
                        Capsule()
                            .frame(width: lineWidth, height: max(0, height - edgeInset - lowerStart))
                            .offset(y: lowerStart)
                    }
                    if filled {
                        Circle()
                            .frame(width: knobDiameter, height: knobDiameter)
                            .offset(y: cy - knobDiameter / 2)
                    } else {
                        Circle()
                            .stroke(lineWidth: lineWidth)
                            .frame(width: knobDiameter, height: knobDiameter)
                            .offset(y: cy - knobDiameter / 2)
                    }
                }
                .frame(width: outerDiameter, height: height, alignment: .top)
            }
        }
        .frame(width: height, height: height)
    }
}

/// Translucent single-screen liquid-glass console for presets, 3-band / 10-band
/// biquad EQ, auto/manual anti-clipping pre-amp, and spatial reverb.
struct EqualizerPanelView: View {
    #if os(iOS)
    var onMeasuredContentHeight: ((CGFloat) -> Void)? = nil
    #endif
    @ObservedObject private var store = EqualizerStore.shared

    @State private var showingSaveAlert = false
    @State private var newPresetName = ""

    @State private var renamingPreset: EqualizerPreset?
    @State private var renameText = ""

    @State private var deletingPreset: EqualizerPreset?

    private var selectedCustomPreset: EqualizerPreset? {
        guard let id = store.selectedPresetID else { return nil }
        return store.customPresets.first { $0.id == id }
    }

    var body: some View {
        Group {
            #if os(iOS)
            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.primary.opacity(0.32))
                    .frame(width: 36, height: 5)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                ScrollView(.vertical, showsIndicators: false) {
                    panelContent
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(key: EqualizerContentHeightKey.self,
                                                       value: proxy.size.height)
                            }
                        )
                }
            }
            .onPreferenceChange(EqualizerContentHeightKey.self) { contentHeight in
                guard contentHeight > 0 else { return }
                // 25pt accounts for the top drag handle capsule (12 + 5 + 8).
                onMeasuredContentHeight?(ceil(contentHeight) + 25)
            }
            .onAppear { IOSSystemVolumeHUDCoordinator.shared.beginPassthrough() }
            .onDisappear { IOSSystemVolumeHUDCoordinator.shared.endPassthrough() }
            #else
            panelContent
                .focusEffectDisabled()
                .background(EqualizerPopoverFocusSuppressor())
            #endif
        }
        .alert("保存为自定义预设", isPresented: $showingSaveAlert) {
            TextField("预设名称", text: $newPresetName)
            Button("取消", role: .cancel) { newPresetName = "" }
            Button("保存") {
                _ = store.saveCustomPreset(name: newPresetName)
                newPresetName = ""
            }
            .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("重命名预设", isPresented: Binding(
            get: { renamingPreset != nil },
            set: { if !$0 { renamingPreset = nil } }
        )) {
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) {
                renamingPreset = nil
                renameText = ""
            }
            Button("确定") {
                if let preset = renamingPreset {
                    store.renameCustomPreset(id: preset.id, to: renameText)
                }
                renamingPreset = nil
                renameText = ""
            }
            .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("删除自定义预设", isPresented: Binding(
            get: { deletingPreset != nil },
            set: { if !$0 { deletingPreset = nil } }
        )) {
            Button("取消", role: .cancel) { deletingPreset = nil }
            Button("删除", role: .destructive) {
                if let preset = deletingPreset {
                    store.deleteCustomPreset(id: preset.id)
                }
                deletingPreset = nil
            }
        } message: {
            Text("确定删除「\(deletingPreset?.name ?? "")」吗？此操作无法撤销。")
        }
    }

    #if os(iOS)
    private let sectionSpacing: CGFloat = 15
    private let horizontalPadding: CGFloat = 22
    private let topPadding: CGFloat = 10
    private let bottomPadding: CGFloat = 22
    private let presetSpacing: CGFloat = 10
    private let eqSpacing: CGFloat = 12
    private let threeBandSpacing: CGFloat = 14
    private let tenBandSliderHeight: CGFloat = 136
    private let tenBandItemSpacing: CGFloat = 6
    private let tenBandLabelSize: CGFloat = 10
    private let tenBandLabelHeight: CGFloat = 13
    private let reverbSpacing: CGFloat = 10
    private let pillSpacing: CGFloat = 8
    private let pillHorizontalPadding: CGFloat = 13
    private let pillVerticalPadding: CGFloat = 7
    private let sectionHeaderFont: Font = .subheadline.weight(.medium)
    private let sectionActionFont: Font = .subheadline
    private let detailFont: Font = .caption
    private func pillFont(selected: Bool) -> Font { .subheadline.weight(selected ? .semibold : .regular) }
    #else
    private let sectionSpacing: CGFloat = 12
    private let horizontalPadding: CGFloat = 18
    private let topPadding: CGFloat = 18
    private let bottomPadding: CGFloat = 16
    private let presetSpacing: CGFloat = 8
    private let eqSpacing: CGFloat = 10
    private let threeBandSpacing: CGFloat = 10
    private let tenBandSliderHeight: CGFloat = 116
    private let tenBandItemSpacing: CGFloat = 4
    private let tenBandLabelSize: CGFloat = 9
    private let tenBandLabelHeight: CGFloat = 11
    private let reverbSpacing: CGFloat = 8
    private let pillSpacing: CGFloat = 6
    private let pillHorizontalPadding: CGFloat = 10
    private let pillVerticalPadding: CGFloat = 5
    private let sectionHeaderFont: Font = .caption.weight(.semibold)
    private let sectionActionFont: Font = .caption
    private let detailFont: Font = .caption2
    private func pillFont(selected: Bool) -> Font { .caption.weight(selected ? .semibold : .regular) }
    #endif

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: sectionSpacing) {
            headerRow
            Divider().opacity(0.35)
            presetSection
            Divider().opacity(0.35)
            eqSection
            Divider().opacity(0.35)
            reverbSection
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                #if os(iOS)
                Text("音效均衡器")
                    .font(.title3.weight(.semibold))
                Text(store.isEnabled ? store.activePresetName : "已关闭")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                #else
                Text("音效均衡器")
                    .font(.headline)
                Text(store.isEnabled ? store.activePresetName : "已关闭")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                #endif
            }
            Spacer()
            Button("重置") {
                store.resetAll()
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
            .disabled(!store.hasAnyEffectConfigured)
            Toggle("启用音效均衡器", isOn: $store.isEnabled)
                .labelsHidden()
                #if os(macOS)
                .toggleStyle(.switch)
                .controlSize(.small)
                #endif
        }
    }

    // MARK: - Presets (Custom First)

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: presetSpacing) {
            HStack {
                Text("预设")
                    .font(sectionHeaderFont)
                    .foregroundStyle(.secondary)
                Spacer()
                if let custom = selectedCustomPreset {
                    Menu {
                        Button {
                            renameText = custom.name
                            renamingPreset = custom
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            deletingPreset = custom
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    } label: {
                        Label("编辑", systemImage: "ellipsis.circle")
                            .font(sectionActionFont)
                            .frame(height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .accessibilityLabel("管理当前自定义预设")
                } else {
                    Button {
                        newPresetName = ""
                        showingSaveAlert = true
                    } label: {
                        Label("存为预设", systemImage: "plus.circle")
                            .font(sectionActionFont)
                            .frame(height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                }
            }
            .frame(height: 24)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: pillSpacing) {
                    ForEach(store.allPresets) { preset in
                        let isSelected = store.selectedPresetID == preset.id
                        Button {
                            store.applyPreset(preset)
                        } label: {
                            HStack(spacing: 3) {
                                if !preset.isBuiltIn {
                                    Image(systemName: "person.fill")
                                        .font(.system(size: 8, weight: .semibold))
                                        .opacity(0.9)
                                }
                                Text(preset.name)
                                    .font(pillFont(selected: isSelected))
                            }
                            .padding(.horizontal, pillHorizontalPadding)
                            .padding(.vertical, pillVerticalPadding)
                            .background(
                                Capsule().fill(isSelected ? Color.accentColor : Color.primary.opacity(0.1))
                            )
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if !preset.isBuiltIn {
                                Button {
                                    renameText = preset.name
                                    renamingPreset = preset
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    deletingPreset = preset
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 1)
            }
        }
    }

    // MARK: - Equalizer Sliders

    private var eqSection: some View {
        VStack(alignment: .leading, spacing: eqSpacing) {
            HStack {
                Text("均衡器")
                    .font(sectionHeaderFont)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("调节模式", selection: $store.mode) {
                    ForEach(EqualizerMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 120)
                .accessibilityLabel("调节模式")
            }

            if store.mode == .threeBand {
                threeBandSliders
            } else {
                tenBandSliders
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield")
                        .font(detailFont)
                        .foregroundStyle(.secondary)
                    Text("前置防削波")
                        .font(detailFont)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if store.isPreampAuto {
                        Text("自动")
                            .font(detailFont)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("恢复自动") {
                            store.resetPreampToAuto()
                        }
                        .font(detailFont)
                        .buttonStyle(.borderless)
                        .disabled(!store.isEnabled)
                    }
                    Text(formatGain(store.effectivePreampGain))
                        .font(detailFont.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 48, alignment: .trailing)
                }
                Slider(
                    value: Binding(
                        get: { Double(store.effectivePreampGain) },
                        set: { store.setManualPreampGain(Float($0)) }
                    ),
                    in: Double(EqualizerStore.preampRange.lowerBound)...Double(EqualizerStore.preampRange.upperBound),
                    step: 0.5
                )
                .disabled(!store.isEnabled)
            }
            .opacity(store.isEnabled ? 1 : 0.55)
        }
    }

    private var threeBandSliders: some View {
        let macro = store.threeBandGains
        return VStack(spacing: threeBandSpacing) {
            ForEach(0..<3, id: \.self) { index in
                let value = macro[index]
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(EqualizerStore.threeBandLabels[index])
                            #if os(iOS)
                            .font(.subheadline.weight(.medium))
                            #else
                            .font(.caption.weight(.medium))
                            #endif
                        Spacer()
                        Text(formatGain(value))
                            .font(detailFont.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(value) },
                            set: { store.setThreeBandGain(band: index, value: Float($0)) }
                        ),
                        in: Double(EqualizerStore.gainRange.lowerBound)...Double(EqualizerStore.gainRange.upperBound),
                        step: 0.5
                    )
                    .disabled(!store.isEnabled)
                }
            }
        }
    }

    private var tenBandSliders: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<EqualizerStore.bandCount, id: \.self) { index in
                let value = store.gains[index]
                VStack(spacing: tenBandItemSpacing) {
                    Text(formatCompactGain(value))
                        .font(.system(size: tenBandLabelSize, weight: .medium).monospacedDigit())
                        .foregroundStyle(abs(value) >= 0.5 && store.isEnabled ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(height: tenBandLabelHeight)

                    VerticalEqualizerSlider(
                        value: Binding(
                            get: { value },
                            set: { store.setBandGain(index, value: $0) }
                        ),
                        range: EqualizerStore.gainRange,
                        isEnabled: store.isEnabled
                    )
                    .frame(height: tenBandSliderHeight)

                    Text(EqualizerStore.frequencyLabels[index])
                        .font(.system(size: tenBandLabelSize).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(height: tenBandLabelHeight)
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - Spatial Reverb

    private var reverbSection: some View {
        VStack(alignment: .leading, spacing: reverbSpacing) {
            HStack {
                Text("空间混响")
                    .font(sectionHeaderFont)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(store.reverbPreset == .off ? "关闭" : "\(store.reverbPreset.title) \(Int(store.reverbMix.rounded()))%")
                    .font(detailFont.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: pillSpacing) {
                    ForEach(EqualizerReverbPreset.allCases) { preset in
                        let isSelected = store.reverbPreset == preset
                        Button {
                            store.reverbPreset = preset
                        } label: {
                            Text(preset.title)
                                .font(pillFont(selected: isSelected))
                                .padding(.horizontal, pillHorizontalPadding)
                                .padding(.vertical, pillVerticalPadding)
                                .background(
                                    Capsule().fill(isSelected ? Color.accentColor : Color.primary.opacity(0.1))
                                )
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!store.isEnabled)
                    }
                }
                .padding(.vertical, 1)
            }

            if store.reverbPreset != .off {
                HStack(spacing: 8) {
                    Text("强度")
                        .font(detailFont)
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(store.reverbMix) },
                            set: { store.reverbMix = Float($0.rounded()) }
                        ),
                        in: Double(EqualizerStore.reverbMixRange.lowerBound)...Double(EqualizerStore.reverbMixRange.upperBound)
                    )
                    .disabled(!store.isEnabled)
                    Text("\(Int(store.reverbMix.rounded()))%")
                        .font(detailFont.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
                .padding(.top, 2)
            }
        }
        .opacity(store.isEnabled ? 1 : 0.55)
    }

    // MARK: - Helpers

    private func formatGain(_ value: Float) -> String {
        let rounded = (value * 2).rounded() / 2
        if abs(rounded) < 0.01 { return "0 dB" }
        return String(format: "%+.1f dB", rounded)
    }

    private func formatCompactGain(_ value: Float) -> String {
        let rounded = value.rounded()
        if abs(rounded) < 0.01 { return "0" }
        return String(format: "%+.0f", rounded)
    }
}

// MARK: - Vertical Band Slider

private struct VerticalEqualizerSlider: View {
    @Binding var value: Float
    let range: ClosedRange<Float>
    let isEnabled: Bool

    var body: some View {
        GeometryReader { geometry in
            let height = max(geometry.size.height, 1)
            let span = range.upperBound - range.lowerBound
            let normalized = CGFloat((value - range.lowerBound) / span)
            let thumbY = height * (1 - normalized)
            let zeroY = height * (1 - CGFloat((0 - range.lowerBound) / span))
            let centerX = geometry.size.width / 2

            ZStack {
                Capsule()
                    .fill(Color.primary.opacity(0.18))
                    .frame(width: 3.5, height: height)

                Rectangle()
                    .fill(Color.primary.opacity(0.35))
                    .frame(width: 10, height: 1)
                    .position(x: centerX, y: zeroY)

                Capsule()
                    .fill(isEnabled ? Color.accentColor : Color.secondary.opacity(0.4))
                    .frame(width: 3.5, height: max(abs(thumbY - zeroY), 2))
                    .position(x: centerX, y: (thumbY + zeroY) / 2)

                Circle()
                    .fill(isEnabled ? Color.white : Color.secondary.opacity(0.6))
                    .overlay(
                        Circle()
                            .stroke(Color.black.opacity(0.14), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                    .frame(width: 16, height: 16)
                    .position(x: centerX, y: thumbY)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard isEnabled else { return }
                        let clampedY = min(max(gesture.location.y, 0), height)
                        let fraction = Float(1 - clampedY / height)
                        let raw = range.lowerBound + fraction * span
                        let snapped = (raw * 2).rounded() / 2
                        value = min(max(snapped, range.lowerBound), range.upperBound)
                    }
            )
            .opacity(isEnabled ? 1 : 0.45)
        }
    }
}

#if os(macOS)
/// Prevents macOS `NSPopover` from auto-focusing the first AppKit control ("重置")
/// and drawing an `NSFocusRing` when the equalizer popover opens or becomes key.
private struct EqualizerPopoverFocusSuppressor: NSViewRepresentable {
    func makeNSView(context: Context) -> FocusSuppressingView {
        FocusSuppressingView()
    }

    func updateNSView(_ nsView: FocusSuppressingView, context: Context) {
        nsView.suppressFocusRings()
    }

    final class FocusSuppressingView: NSView {
        nonisolated(unsafe) private var keyObserver: NSObjectProtocol?

        deinit {
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
                self.keyObserver = nil
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            keyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: nil
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    self.clearInitialFocus(in: window)
                }
            }
            clearInitialFocus(in: window)
        }

        func suppressFocusRings() {
            guard let root = window?.contentView else { return }
            Self.disableFocusRings(in: root)
        }

        private func clearInitialFocus(in window: NSWindow) {
            if let root = window.contentView {
                Self.disableFocusRings(in: root)
            }
            window.initialFirstResponder = nil
            window.makeFirstResponder(nil)
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window else { return }
                if let root = window.contentView {
                    Self.disableFocusRings(in: root)
                }
                window.initialFirstResponder = nil
                window.makeFirstResponder(nil)
            }
        }

        private static func disableFocusRings(in view: NSView) {
            if view.focusRingType != .none {
                view.focusRingType = .none
            }
            for subview in view.subviews {
                disableFocusRings(in: subview)
            }
        }
    }
}
#endif

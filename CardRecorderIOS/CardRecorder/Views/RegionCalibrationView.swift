import PhotosUI
import SwiftUI

struct RegionCalibrationView: View {
    enum EditableTarget: String, CaseIterable, Identifiable {
        case hand = "手牌区"
        case player2 = "上家(player2)"
        case player1 = "下家(player1)"

        var id: String { rawValue }

        var color: Color {
            switch self {
            case .hand: return .green
            case .player2: return .blue
            case .player1: return .orange
            }
        }
    }

    @ObservedObject var viewModel: RecorderViewModel
    @State private var selectedTarget: EditableTarget = .hand
    @State private var pickerItem: PhotosPickerItem?

    var body: some View {
        NavigationStack {
            Form {
                Section("参考游戏截图（横屏）") {
                    previewCanvas
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Label("从相册选择游戏截图用于校准", systemImage: "photo.fill")
                    }
                    .onChange(of: pickerItem) { item in
                        guard let item else { return }
                        Task {
                            if let data = try? await item.loadTransferable(type: Data.self),
                               let image = UIImage(data: data) {
                                viewModel.referenceScreenshot = image
                            }
                        }
                    }
                }

                Section("编辑区域（归一化 0.0 ~ 1.0，自动适配屏幕）") {
                    Picker("当前区域", selection: $selectedTarget) {
                        ForEach(EditableTarget.allCases) { target in
                            Text(target.rawValue).tag(target)
                        }
                    }
                    .pickerStyle(.segmented)

                    regionSliders(for: selectedRegionBinding)

                    Button("恢复原项目 3200×1440 默认比例") {
                        viewModel.resetRegionsToDefault()
                    }
                }
            }
            .navigationTitle("识别区域校准")
        }
    }

    private var previewCanvas: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                if let image = viewModel.referenceScreenshot {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .overlay {
                            GeometryReader { imgGeo in
                                regionOverlay(viewModel.config.handRegion, label: "手牌", color: .green, in: imgGeo.size)
                                regionOverlay(viewModel.config.player2Region, label: "上家", color: .blue, in: imgGeo.size)
                                regionOverlay(viewModel.config.player1Region, label: "下家", color: .orange, in: imgGeo.size)
                            }
                        }
                } else {
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.black.opacity(0.08))
                        regionOverlay(viewModel.config.handRegion, label: "手牌", color: .green, in: geometry.size)
                        regionOverlay(viewModel.config.player2Region, label: "上家", color: .blue, in: geometry.size)
                        regionOverlay(viewModel.config.player1Region, label: "下家", color: .orange, in: geometry.size)
                    }
                }
            }
        }
        .aspectRatio(CardDetectionConfig.referenceWidth / CardDetectionConfig.referenceHeight, contentMode: .fit)
        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
    }

    private func regionOverlay(_ region: NormalizedRegion, label: String, color: Color, in size: CGSize) -> some View {
        let c = region.clamped
        let rect = CGRect(
            x: c.x * size.width,
            y: c.y * size.height,
            width: c.width * size.width,
            height: c.height * size.height
        )
        return Rectangle()
            .stroke(color, lineWidth: 2)
            .background(color.opacity(0.18))
            .frame(width: rect.width, height: rect.height)
            .overlay(alignment: .topLeading) {
                Text(label)
                    .font(.caption2.bold())
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(color)
                    .foregroundColor(.white)
            }
            .position(x: rect.midX, y: rect.midY)
    }

    private var selectedRegionBinding: Binding<NormalizedRegion> {
        switch selectedTarget {
        case .hand: return $viewModel.config.handRegion
        case .player1: return $viewModel.config.player1Region
        case .player2: return $viewModel.config.player2Region
        }
    }

    @ViewBuilder
    private func regionSliders(for binding: Binding<NormalizedRegion>) -> some View {
        sliderRow(title: "左边距 X", value: Binding(
            get: { binding.wrappedValue.x },
            set: { binding.wrappedValue.x = $0; viewModel.saveConfig() }
        ), range: 0...0.95)
        sliderRow(title: "顶边距 Y", value: Binding(
            get: { binding.wrappedValue.y },
            set: { binding.wrappedValue.y = $0; viewModel.saveConfig() }
        ), range: 0...0.95)
        sliderRow(title: "宽度 W", value: Binding(
            get: { binding.wrappedValue.width },
            set: { binding.wrappedValue.width = $0; viewModel.saveConfig() }
        ), range: 0.05...1.0)
        sliderRow(title: "高度 H", value: Binding(
            get: { binding.wrappedValue.height },
            set: { binding.wrappedValue.height = $0; viewModel.saveConfig() }
        ), range: 0.05...0.6)
    }

    private func sliderRow(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: "%.3f", value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            Slider(value: value, in: range)
        }
    }
}

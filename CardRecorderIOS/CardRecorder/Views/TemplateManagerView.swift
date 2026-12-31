import PhotosUI
import SwiftUI

struct TemplateManagerView: View {
    @ObservedObject var viewModel: RecorderViewModel
    @State private var activeSlot: CardTemplateSlot?
    @State private var pickerItem: PhotosPickerItem?
    @State private var sourceImage: UIImage?
    @State private var cropRegion = NormalizedRegion(x: 0.4, y: 0.4, width: 0.08, height: 0.14)
    @State private var alertMessage: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("模板匹配（NCC）需要 15 张点数模板（point1 ~ point15）。点击任意卡片可从游戏截图中裁剪保存，保存在 App Group 中与录屏扩展共享。")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(CardTemplateSlot.allCases) { slot in
                            Button {
                                activeSlot = slot
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(Color(.tertiarySystemGroupedBackground))
                                            .frame(height: 58)
                                        if let img = viewModel.templateImage(for: slot) {
                                            Image(uiImage: img)
                                                .resizable()
                                                .scaledToFit()
                                                .frame(height: 48)
                                                .padding(4)
                                        } else {
                                            Text("未录入")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                        }
                                    }
                                    Text(slot.displayName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.primary)
                                    Text(slot.fileName)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                .padding(8)
                                .background(Color(.secondarySystemGroupedBackground))
                                .cornerRadius(12)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("模板管理 (\(viewModel.loadedTemplateCount)/15)")
            .sheet(item: $activeSlot) { slot in
                templateEditorSheet(for: slot)
            }
            .alert("提示", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private func templateEditorSheet(for slot: CardTemplateSlot) -> some View {
        NavigationStack {
            Form {
                Section("目标模板：\(slot.displayName) (\(slot.fileName))") {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Label("选择截图以裁剪", systemImage: "photo")
                    }
                    .onChange(of: pickerItem) { item in
                        guard let item else { return }
                        Task {
                            if let data = try? await item.loadTransferable(type: Data.self),
                               let image = UIImage(data: data) {
                                sourceImage = image
                            }
                        }
                    }

                    if let img = sourceImage ?? viewModel.referenceScreenshot {
                        GeometryReader { geo in
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(width: geo.size.width, height: geo.size.height)
                                .overlay {
                                    let c = cropRegion.clamped
                                    Rectangle()
                                        .stroke(Color.red, lineWidth: 2)
                                        .background(Color.red.opacity(0.15))
                                        .frame(width: c.width * geo.size.width, height: c.height * geo.size.height)
                                        .position(
                                            x: (c.x + c.width / 2) * geo.size.width,
                                            y: (c.y + c.height / 2) * geo.size.height
                                        )
                                }
                        }
                        .aspectRatio(img.size.width / max(1, img.size.height), contentMode: .fit)
                    } else {
                        Text("先从相册选一张游戏截图（建议横屏清晰截图）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section("裁剪框") {
                    slider("X", value: $cropRegion.x, range: 0...0.98)
                    slider("Y", value: $cropRegion.y, range: 0...0.98)
                    slider("宽 W", value: $cropRegion.width, range: 0.02...0.4)
                    slider("高 H", value: $cropRegion.height, range: 0.02...0.4)
                }

                Section {
                    Button("保存模板到 \(slot.fileName)") {
                        guard let img = sourceImage ?? viewModel.referenceScreenshot else {
                            alertMessage = "请先选择一张游戏截图"
                            return
                        }
                        do {
                            try viewModel.saveCroppedTemplate(from: img, region: cropRegion, slot: slot)
                            activeSlot = nil
                        } catch {
                            alertMessage = error.localizedDescription
                        }
                    }
                    .disabled((sourceImage ?? viewModel.referenceScreenshot) == nil)

                    if viewModel.hasCustomTemplate(for: slot) {
                        Button("删除已录入模板", role: .destructive) {
                            viewModel.deleteCustomTemplate(for: slot)
                            activeSlot = nil
                        }
                    }
                }
            }
            .navigationTitle("录入 \(slot.displayName)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { activeSlot = nil }
                }
            }
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 44, alignment: .leading).font(.caption)
            Slider(value: value, in: range)
            Text(String(format: "%.3f", value.wrappedValue))
                .font(.caption.monospacedDigit())
                .frame(width: 44, alignment: .trailing)
        }
    }
}

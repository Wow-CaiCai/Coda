import PhotosUI
import SwiftUI

struct RecorderDashboardView: View {
    @ObservedObject var viewModel: RecorderViewModel
    @ObservedObject var pipController: PiPCardOverlayController

    @State private var handPhotoItem: PhotosPickerItem?
    @State private var playedPhotoItem: PhotosPickerItem?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 7)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusBanner
                    pipPreviewCard
                    controlButtons
                    remainingBoard
                    opponentSummary
                    historyCard
                    screenshotTestCard
                }
                .padding()
            }
            .navigationTitle("斗地主记牌器")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("撤销") {
                        viewModel.undoLastAction()
                    }
                    .disabled(viewModel.state.history.isEmpty)
                }
            }
            .onChange(of: handPhotoItem) { item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        viewModel.referenceScreenshot = image
                        viewModel.analyzeScreenshot(image, asHandInit: true)
                    }
                    handPhotoItem = nil
                }
            }
            .onChange(of: playedPhotoItem) { item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        viewModel.referenceScreenshot = image
                        viewModel.analyzeScreenshot(image, asHandInit: false)
                    }
                    playedPhotoItem = nil
                }
            }
        }
    }

    private var statusBanner: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(viewModel.state.isBroadcastActive ? (viewModel.state.isMonitoring ? Color.green : Color.orange) : Color.gray)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.state.statusMessage)
                    .font(.subheadline.weight(.medium))
                Text("模式：\(viewModel.config.recognitionMode.shortTitle) · 模板：\(viewModel.loadedTemplateCount)/15 · 已扫描：\(viewModel.state.scanCount)次")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text("剩 \(viewModel.state.totalRemaining)")
                .font(.headline.monospacedDigit())
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.14))
                .cornerRadius(8)
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(12)
    }

    private var pipPreviewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("画中画悬浮窗预览", systemImage: "pip.enter")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(pipController.isPiPActive ? "关闭悬浮窗" : "开启悬浮窗") {
                    pipController.togglePiP()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!pipController.isPiPSupported)
            }

            PiPPreviewLayerView(displayLayer: pipController.displayLayer)
                .frame(maxWidth: .infinity)
                .aspectRatio(CGFloat(PiPBoardRenderer.width) / CGFloat(PiPBoardRenderer.height), contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                )

            if !pipController.statusNote.isEmpty {
                Text(pipController.statusNote)
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Text("iOS 不允许普通悬浮窗覆盖其他 App；开启画中画后切到游戏即可悬浮显示。双击画中画可触发「识别手牌」。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(12)
    }

    private var controlButtons: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    BroadcastPickerView(preferredExtension: viewModel.broadcastExtensionBundleID)
                        .frame(width: 36, height: 36)
                        .background(Color.red)
                        .clipShape(Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewModel.state.isBroadcastActive ? "屏幕录制中" : "开启屏幕录制")
                            .font(.subheadline.weight(.semibold))
                        Text("选择「斗地主记牌器录屏」")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .cornerRadius(12)

                Button {
                    viewModel.triggerInitializeHand()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "hand.raised.fill")
                        Text("识别手牌")
                            .font(.caption.weight(.semibold))
                    }
                    .frame(width: 82, height: 52)
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: 10) {
                Button {
                    viewModel.toggleMonitoring()
                } label: {
                    Label(viewModel.state.isMonitoring ? "暂停识别" : "继续识别",
                          systemImage: viewModel.state.isMonitoring ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    viewModel.startNewRound()
                } label: {
                    Label("新一局 / 重置", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var remainingBoard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("剩余牌数（点一下减 1，长按加 1）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(CardRank.douDizhuOrder) { rank in
                    let count = viewModel.state.remainingCounts[rank.rawValue]
                    VStack(spacing: 4) {
                        Text(rank.displayName)
                            .font(.subheadline.weight(.bold))
                            .foregroundColor(rank == .joker ? .orange : .primary)
                        Text("\(count)")
                            .font(.title3.weight(.heavy).monospacedDigit())
                            .foregroundColor(countColor(count: count, rank: rank))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(cellBackground(count: count, rank: rank))
                    .cornerRadius(10)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        viewModel.adjustCard(rank, delta: -1)
                    }
                    .onLongPressGesture {
                        viewModel.adjustCard(rank, delta: +1)
                    }
                }
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(12)
    }

    private var opponentSummary: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("上家最近出牌（player2）")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(CardRank.formatPlayed(viewModel.state.player2LastPlayed))
                    .font(.headline)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground))
            .cornerRadius(12)

            VStack(alignment: .leading, spacing: 4) {
                Text("下家最近出牌（player1）")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(CardRank.formatPlayed(viewModel.state.player1LastPlayed))
                    .font(.headline)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground))
            .cornerRadius(12)
        }
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最近记录")
                .font(.subheadline.weight(.semibold))
            if viewModel.state.history.isEmpty {
                Text("暂无出牌记录")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(Array(viewModel.state.history.suffix(5).reversed().enumerated()), id: \.offset) { _, record in
                    HStack {
                        Text(record.summary)
                            .font(.caption)
                        Spacer()
                        Text(formatTime(record.timestamp))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(12)
    }

    private var screenshotTestCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("截图识别测试（无需开启录屏）")
                .font(.subheadline.weight(.semibold))

            HStack(spacing: 10) {
                PhotosPicker(selection: $handPhotoItem, matching: .images) {
                    Label("选截图识别手牌", systemImage: "photo")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                PhotosPicker(selection: $playedPhotoItem, matching: .images) {
                    Label("选截图识别出牌", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            if !viewModel.lastTestSummary.isEmpty {
                Text(viewModel.lastTestSummary)
                    .font(.caption)
                    .foregroundColor(.accentColor)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(12)
    }

    private func countColor(count: Int, rank: CardRank) -> Color {
        if count == 0 { return .secondary.opacity(0.45) }
        if count == 4 || (rank == .joker && count == 2) { return .red }
        return .primary
    }

    private func cellBackground(count: Int, rank: CardRank) -> Color {
        if count == 0 { return Color.gray.opacity(0.08) }
        if count == 4 && rank != .joker { return Color.red.opacity(0.14) }
        if rank == .joker && count > 0 { return Color.orange.opacity(0.16) }
        return Color.primary.opacity(0.06)
    }

    private func formatTime(_ ts: TimeInterval) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date(timeIntervalSince1970: ts))
    }
}

import SwiftUI

struct SettingsView: View {
    @ObservedObject var viewModel: RecorderViewModel

    var body: some View {
        NavigationStack {
            Form {
                Section("识别引擎") {
                    Picker("识别方式", selection: Binding(
                        get: { viewModel.config.recognitionMode },
                        set: { viewModel.config.recognitionMode = $0; viewModel.saveConfig() }
                    )) {
                        ForEach(RecognitionMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.inline)

                    Text("模板匹配忠实还原原 Android 项目原理（2× 下采样 + NCC 归一化互相关 + 重叠抑制）。如果尚未录入 15 张模板，可先切换为 Apple Vision OCR。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("采样与阈值") {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("截帧间隔")
                            Spacer()
                            Text(String(format: "%.1f 秒", viewModel.config.pollIntervalSeconds))
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: Binding(
                            get: { viewModel.config.pollIntervalSeconds },
                            set: { viewModel.config.pollIntervalSeconds = $0; viewModel.saveConfig() }
                        ), in: 0.5...5.0, step: 0.5)
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("模板匹配阈值")
                            Spacer()
                            Text(String(format: "%.2f", viewModel.config.matchThreshold))
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: Binding(
                            get: { viewModel.config.matchThreshold },
                            set: { viewModel.config.matchThreshold = $0; viewModel.saveConfig() }
                        ), in: 0.60...0.98, step: 0.01)
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("手牌模板基准宽（3200px）")
                            Spacer()
                            Text("\(Int(viewModel.config.handTemplateBaseWidth))")
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: Binding(
                            get: { viewModel.config.handTemplateBaseWidth },
                            set: { viewModel.config.handTemplateBaseWidth = $0; viewModel.saveConfig() }
                        ), in: 30...160, step: 2)
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("出牌模板基准宽（3200px）")
                            Spacer()
                            Text("\(Int(viewModel.config.playedTemplateBaseWidth))")
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: Binding(
                            get: { viewModel.config.playedTemplateBaseWidth },
                            set: { viewModel.config.playedTemplateBaseWidth = $0; viewModel.saveConfig() }
                        ), in: 20...120, step: 2)
                    }
                }

                Section("扩展通信状态") {
                    HStack {
                        Text("App Group")
                        Spacer()
                        Text(viewModel.isUsingAppGroup ? "已连接" : "未生效（降级本地）")
                            .foregroundColor(viewModel.isUsingAppGroup ? .green : .orange)
                    }
                    Text(SharedStore.appGroupIdentifier)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                    if !viewModel.isUsingAppGroup {
                        Text("部分免费侧载工具会移除 App Group 权限；建议使用 AltStore / SideStore 或带扩展能力的证书签名，以实现主 App 与录屏扩展实时共享状态。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section("工作原理") {
                    Text("1. 开启 ReplayKit 屏幕录制与画中画悬浮窗；\n2. 发牌后点击「识别手牌」（或双击画中画），减去自己手牌；\n3. 录屏扩展按设定间隔裁剪上家 / 下家出牌区，对比上一帧（isChange），变化则扣除剩余牌数；\n4. 随时可手动点击牌面加减或撤销误识别。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
        }
    }
}

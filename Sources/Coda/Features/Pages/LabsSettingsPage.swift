import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Dedicated second-level Settings page for experimental features across macOS, iPadOS, and iOS.
struct LabsSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var modelManager = VocalModelManager.shared
    @StateObject private var fileImporter = FilePicker()
    @State private var showingDownloadSheet = false
    @State private var downloadURLText = ""
    @State private var downloadSHA256Text = ""
    @State private var showingDeleteConfirm = false
    @State private var pickerErrorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Group {
                    SettingsPageHeader("实验性功能")

                    equalizerSection

                    vocalSeparationSection
                }
                .pageFormRows()
            }
            .pageFormStyle()
            .nativeTabBarScrolling()
            .filePickerHost(fileImporter)
        }
        .navigationTitle("实验性功能")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: $showingDownloadSheet) {
            downloadSheet
        }
        .alert("删除已导入模型", isPresented: $showingDeleteConfirm) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                modelManager.removeInstalledModel()
            }
        } message: {
            Text("删除后需要重新导入或下载模型才能开启人声分离，且下次开启将重新提醒内存占用。")
        }
        .alert("无法读取文件", isPresented: Binding(
            get: { pickerErrorMessage != nil },
            set: { if !$0 { pickerErrorMessage = nil } }
        )) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(pickerErrorMessage ?? "")
        }
    }

    @ViewBuilder
    private var equalizerSection: some View {
        Section {
            Toggle(isOn: $settings.equalizerFeatureEnabled) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("音效均衡器")
                    Text("在播放页底部显示音效入口")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel("音效均衡器")
            .accessibilityIdentifier("equalizerFeatureToggle")
        } header: {
            Text("音效")
        } footer: {
            Text("关闭后还原原声，保留已有预设。")
        }
    }

    @ViewBuilder
    private var vocalSeparationSection: some View {
        Section {
            Toggle(isOn: $settings.vocalSeparationEnabled) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("实时人声分离")
                    Text("在歌词页显示麦克风按钮，开启跟唱与伴奏模式")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel("实时人声分离")
            .accessibilityIdentifier("vocalSeparationToggle")

            if settings.vocalSeparationEnabled {
                modelStatusRow

                if modelManager.state.isBusy {
                    Button("取消", role: .destructive) {
                        modelManager.cancelOngoingOperation()
                    }
                } else {
                    Button {
                        modelManager.downloadDefaultModel()
                    } label: {
                        Label(
                            modelManager.isReady ? "重新下载默认模型" : "下载默认模型",
                            systemImage: "arrow.down.circle"
                        )
                    }
                    .accessibilityIdentifier("downloadDefaultVocalModelButton")

                    Button {
                        presentLocalModelPicker()
                    } label: {
                        Label(
                            modelManager.isReady ? "重新从本地导入模型" : "从本地导入模型",
                            systemImage: "square.and.arrow.down"
                        )
                    }
                    .accessibilityIdentifier("importVocalModelButton")

                    Button {
                        showingDownloadSheet = true
                    } label: {
                        Label("从直链下载模型", systemImage: "icloud.and.arrow.down")
                    }
                    .accessibilityIdentifier("downloadVocalModelButton")

                    if modelManager.isReady {
                        Button(role: .destructive) {
                            showingDeleteConfirm = true
                        } label: {
                            Label("删除已导入模型", systemImage: "trash")
                        }
                        .accessibilityIdentifier("removeVocalModelButton")
                    }
                }
            }
        } header: {
            Text("实时人声分离")
        } footer: {
            Text("默认模型来自 GitHub Releases，支持 .zip / .aar / .mlpackage 模型文件，仅在本机离线运行。开启后在歌词页点击麦克风即可随时开启或关闭，关闭后将自动释放模型内存。")
        }
    }

    @ViewBuilder
    private var modelStatusRow: some View {
        switch modelManager.state {
        case .notInstalled:
            HStack(spacing: Theme.Spacing.small) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("尚未导入模型")
                    Text("导入模型后，在歌词页点击麦克风即可开启跟唱与伴奏模式（仅已下载或已缓存歌曲可用）")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("正在下载模型…")
                    Spacer()
                    Text("\(Int((progress * 100).rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: progress)
            }

        case .verifying:
            HStack(spacing: Theme.Spacing.small) {
                ProgressView()
                Text("正在校验模型完整性与系统兼容性…")
                    .foregroundStyle(.secondary)
            }

        case .extracting:
            HStack(spacing: Theme.Spacing.small) {
                ProgressView()
                Text("正在解压模型包…")
                    .foregroundStyle(.secondary)
            }

        case .compiling:
            HStack(spacing: Theme.Spacing.small) {
                ProgressView()
                Text("正在为当前设备编译神经网络模型（约需数秒）…")
                    .foregroundStyle(.secondary)
            }

        case .ready(let spec, _):
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label(spec.displayName, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: spec.installedSizeBytes, countStyle: .file))
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                Text(spec.outputStem == .vocals
                     ? "已就绪 · 人声精细分离"
                     : "已就绪 · 伴奏分离")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

        case .failed(let message):
            HStack(alignment: .top, spacing: Theme.Spacing.small) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("模型加载失败")
                    Text(message)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var downloadSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://example.com/UVRMDXNet.zip", text: $downloadURLText)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                } header: {
                    Text("模型直链地址（.zip / .aar）")
                }

                Section {
                    TextField("可选，64 位十六进制 SHA-256", text: $downloadSHA256Text)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                } header: {
                    Text("完整性校验（可选）")
                } footer: {
                    Text("填写 SHA-256 后，下载完成会自动校验文件完整性后再解压与编译。")
                }
            }
            .navigationTitle("从直链下载模型")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        showingDownloadSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始下载") {
                        let urlStr = downloadURLText
                        let sha = downloadSHA256Text
                        showingDownloadSheet = false
                        modelManager.downloadModel(from: urlStr, expectedSHA256: sha.isEmpty ? nil : sha)
                    }
                    .disabled(downloadURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 240)
        #endif
    }

    private func presentLocalModelPicker() {
        #if os(iOS)
        // Match PluginsView / CustomSourcesSection / SyncSettingsSection:
        // On re-signed iOS installs, single-selection or open-in-place pickers
        // can leave .zip files unresponsive when tapped. Multiple selection adds
        // the top-right "打开" button, and `asCopy: true` downloads iCloud files
        // and copies them into the sandbox automatically (never combine `.folder`
        // with `asCopy: true` on iOS).
        let types: [UTType] = [.item, .data, .zip]
        let asCopy = true
        let allowsMultipleSelection = true
        #else
        let types: [UTType] = [.item, .folder]
        let asCopy = false
        let allowsMultipleSelection = false
        #endif
        fileImporter.present(types, asCopy: asCopy, allowsMultipleSelection: allowsMultipleSelection) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                guard urls.count == 1 else {
                    pickerErrorMessage = String(localized: "每次只能导入一个模型文件，请重新选择")
                    return
                }
                modelManager.importLocalModel(from: url)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    pickerErrorMessage = error.localizedDescription
                }
            }
        }
    }
}

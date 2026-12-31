# CardRecorderIOS（斗地主记牌器 iOS 版）

参考 [yangdayangda/cardRecorder](https://github.com/yangdayangda/cardRecorder)（Android + OpenCV）的工作原理移植的原生 **iOS / iPadOS 16+** 斗地主记牌器。

## Android 与 iOS 架构对照

| 环节 | 原 Android 项目 | 本 iOS 移植版 |
| --- | --- | --- |
| 屏幕采集 | `MediaProjection` + `VirtualDisplay` + `ImageReader` | **ReplayKit Broadcast Upload Extension**（`CardRecorderBroadcast`，支持跨 App 后台采集） |
| 悬浮显示 | `WindowManager` (`TYPE_APPLICATION_OVERLAY`) | **画中画（PiP）**（`AVSampleBufferDisplayLayer` + `AVPictureInPictureController`，悬浮于游戏上方） |
| 跨组件通信 | 同进程内存 | **App Group** (`group.com.tutubinary.cardrecorder`，无权限时自动降级本地) |
| 图像识别 | OpenCV `pyrDown` + `matchTemplate(TM_CCOEFF_NORMED)` + 重叠抑制 | 纯 Swift **积分图加速 NCC 模板匹配**（零 OpenCV 体积）+ 可选 **Apple Vision OCR**（免模板） |
| 坐标适配 | 3200×1440 像素值 × `ratio` | **归一化区域（0~1）** + App 内可视化截图校准 |
| 状态管理 | `cardCounts[15]` + `isChange(last, current)` | `CardRecorderState`（修复空帧触发问题，支持手动微调与撤销栈） |

## 工程结构

- `project.yml`：XcodeGen 工程定义（包含主 App、Broadcast Extension、Core 单元测试三个 Target）。
- `Shared/`：主 App 与录屏扩展共享的核心逻辑（零 UIKit 依赖，扩展安全）。
- `CardRecorder/`：SwiftUI 主界面、PiP 悬浮窗控制器、截图校准与模板录入工具。
- `CardRecorderBroadcast/`：ReplayKit 屏幕录制上传扩展（裁剪在 `CIImage` 阶段完成，避免触发扩展 50 MB 内存限制）。
- `Tests/`：`CardRecorderCoreTests` 单元测试。

## 本地构建（macOS + Xcode）

```sh
brew install xcodegen
cd CardRecorderIOS
xcodegen generate
open CardRecorderIOS.xcodeproj
```

## GitHub Actions 自动构建 IPA

本分支配置了 [build-card-recorder-ipa.yml](../.github/workflows/build-card-recorder-ipa.yml)：
- 推送到 `feat/ios-card-recorder` 分支或手动点击 **Run workflow** 即可自动：
  1. 用 XcodeGen 生成工程；
  2. 运行 `CardRecorderCoreTests` 单元测试；
  3. 无签名构建 `CardRecorder.app`（内嵌 `CardRecorderBroadcast.appex`）；
  4. 打包输出 `CardRecorder-iOS-<version>-b<build>.ipa` 并上传 Artifact。

## 使用说明与注意事项

1. **侧载签名**：产出的 IPA 为**未签名**包。由于包含 ReplayKit 录屏扩展和 App Group，建议使用 **AltStore / SideStore** 或支持 App Extension 的签名工具安装，以保证主 App 与录屏扩展可以共享实时数据。
2. **模板资源**：由于原参考项目未声明开源许可证，本分支未复制其 `point1.png ~ point15.png`。你可以：
   - 在 App 内 **「模板」** 页直接从自己的游戏截图裁剪录入（自动保存到 App Group 共享目录）；
   - 或在 **「设置」** 页切换为 **Apple Vision OCR**，无需模板即可识别。
3. **游戏内操作**：
   - 打开 App，点击 **「开启悬浮窗」**（画中画）和 **「开启屏幕录制」**（选择「斗地主记牌器录屏」）；
   - 切回游戏，发牌后点击 **「识别手牌」**（或双击画中画悬浮窗）减去自己手牌；
   - 后续扩展会按设定间隔（默认 1.5s）自动识别上家 / 下家出牌并扣除剩余牌数。

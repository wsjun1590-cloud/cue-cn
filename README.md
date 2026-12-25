# 灵动提词（CueCN v1.2.0）— 免费开源 iPhone 双模悬浮语音提词器

基于 MIT 开源项目 [Rickboers/cue](https://github.com/Rickboers/cue) 深度改造的 **中文 + 中英混排 iPhone 语音跟读提词器**，**完全免费、无限文稿、零广告、纯本机离线语音识别**。

## 双模式随心切换

1. **内置原画质 4K 相机模式（推荐，可全屏任意拖动/居中）**
   - 直接调用 iPhone 硬件 `AVCaptureSession` + `AVAssetWriter` 原生管线：**4K 60fps / 4K 30fps / 1080p 60fps**，强制 **Rec.709 SDR（关闭 HDR、不降帧、光学防抖）**，支持 **H.264 / HEVC** 直出保存系统相册，画质与苹果原相机标准录像模式一致。
   - **提词框全屏任意位置自由拖动**：可放正中、贴顶或任意坐标，支持一键「居中/贴顶」、右下角拖拽缩放宽高、三档背景透明度（半透/适中/纯黑），且**不会录进成片**。
   - **零麦克风冲突**：录像收音与语音跟读共用同一路硬件音频流，绝不打断跟读；内置点击对焦测光、双指变焦与可选 **3 秒倒计时**。
2. **画中画悬浮模式（配合苹果原相机）**
   - 采用 iOS 视频通话型画中画（`AVPictureInPictureVideoCallViewController`），切至苹果原相机录 `4K 60fps` 时浮窗常亮不黑屏。
   - 支持 **一键快捷指令自动跳转苹果原相机**（在快捷指令 App 新建「打开相机」→ 打开 App 选「相机」，点「悬浮提词」后自动切进原相机）。

## 核心语音跟读与极简操控

- **中英混排离线语音跟读**：iOS 26+ 自动走低延迟 `SpeechAnalyzer`，兼容 iOS 17–25 离线 `SFSpeechRecognizer`。专为中文优化了逐字切分、标点黏附、40+ 多音字与平翘舌/前后鼻音/`l-n` 同音字容错、中英数字对称规范化，做到 **「说完该行才翻、停口纹丝不动、闲聊不乱跳、跳一整句 5 字内自动追上」**。
- **3 档字号 + 3 档滚速 + 单点暂停**：主屏直切字号（`小 18pt / 中 24pt / 大 32pt`）与匀速滚速（`慢 240 / 中 330 / 快 420 字/分`），轻点提词区文字单点即停/继续。
- **电脑提词板局域网直连（可选）**：同 Wi-Fi 下可直拉本机 `teleprompter_server.py` 最新定稿，不用时零网络请求。

## Windows 获取与安装（零 Mac、完全免费）

1. 本仓库 GitHub Actions（`macos-latest`）自动跑完中英文语音单测并打包无签名 **`CueCN-unsigned.ipa`**。
2. 用 Windows 免费工具 [Sideloadly](https://sideloadly.io/) 拖入 `.ipa` 覆盖安装到 iPhone（不会丢失已有文稿）。

## 开源许可

遵循 [MIT License](LICENSE)，保留上游 [Rickboers/cue](https://github.com/Rickboers/cue) 版权声明。

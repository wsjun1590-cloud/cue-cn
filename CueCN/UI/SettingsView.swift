import SwiftUI
import UIKit

struct SettingsView: View {
    @Bindable private var settings = PrompterSettings.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("默认直接进「内置 4K 相机模式」", isOn: $settings.preferBuiltInCamera)

                    Picker("内置相机画质（SDR Rec.709）", selection: $settings.cameraQuality) {
                        ForEach(CameraQuality.allCases) { q in
                            Text(q.title).tag(q)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("视频编码", selection: $settings.cameraCodec) {
                        ForEach(CameraCodec.allCases) { c in
                            Text(c.title).tag(c)
                        }
                    }
                    .pickerStyle(.segmented)

                    Toggle("前置成片水平镜像", isOn: $settings.mirrorFrontCamera)
                } header: {
                    Text("内置原画质相机（支持自由拖动/居中）")
                } footer: {
                    Text("调用 iPhone 硬件 4K 60fps Rec.709 SDR 原生管线直存相册（关闭 HDR、不压缩），提词框可在屏幕任意位置拖动、缩放和调透明度，并与语音跟读共用同一路麦克风零冲突。拍摄页顶部可随时一键切回「画中画」配合苹果原相机。")
                }

                Section("滚屏模式与速度（3 档）") {
                    Picker("默认模式", selection: $settings.mode) {
                        ForEach(FollowMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)

                    Picker("匀速档位", selection: Binding(
                        get: { settings.scrollSpeedPreset },
                        set: { settings.scrollSpeedPreset = $0 }
                    )) {
                        ForEach(ScrollSpeedPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)

                    SliderRow(title: "匀速微调", value: $settings.autoSpeed, range: 180...520, step: 10) {
                        "\(Int($0)) 字/分"
                    }
                }

                Section {
                    Picker("识别语言", selection: $settings.language) {
                        ForEach(SpeechLanguage.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("仅本机离线语音识别（推荐）", isOn: $settings.onDeviceOnly)
                    Toggle("语音口令控制", isOn: $settings.voiceCommands)
                } header: {
                    Text("语音跟读")
                } footer: {
                    Text(settings.voiceCommands
                         ? "口令示例：「回到顶部」「重来一句」「下一句」「下一段」「暂停提词」「继续提词」。如果口令正好写在台词里，会自动按台词朗读不误触。"
                         : "关闭后仅跟踪你的朗读进度，不响应口令。若 iPhone 未下载离线中文听写包，可先在「设置→通用→键盘」启用听写，或关闭离线限制。")
                }

                Section("字体大小（4 档）与排版") {
                    Picker("字号档位", selection: Binding(
                        get: { settings.fontSizePreset },
                        set: { settings.fontSizePreset = $0 }
                    )) {
                        ForEach(FontSizePreset.allCases) { preset in
                            Text("\(preset.fullTitle) \(Int(preset.points))").tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)

                    SliderRow(title: "字号微调", value: $settings.fontSize, range: 18...56, step: 1) { "\(Int($0)) pt" }
                    SliderRow(title: "左右边距", value: $settings.margin, range: 8...48, step: 2) { "\(Int($0))" }
                    SliderRow(title: "行距", value: $settings.lineSpacing, range: 1.05...1.8, step: 0.05) {
                        String(format: "%.2f", $0)
                    }
                    SliderRow(title: "阅读线位置", value: $settings.readingLine, range: 0...0.45, step: 0.01) {
                        $0 < 0.02 ? "最顶部" : "距顶 \(Int($0 * 100))%"
                    }
                    Toggle("已读文字柔和变暗", isOn: $settings.dimSpoken)
                }

                Section {
                    Picker("悬浮窗形态", selection: $settings.shape) {
                        ForEach(WindowShape.allCases) { Text($0.shortTitle).tag($0) }
                    }
                    .pickerStyle(.segmented)

                    Toggle("点「悬浮提词」自动跳转原相机", isOn: $settings.autoOpenCameraOnFloat)

                    if settings.autoOpenCameraOnFloat {
                        HStack {
                            Text("快捷指令名")
                            Spacer()
                            TextField("打开相机", text: $settings.cameraShortcutName)
                                .multilineTextAlignment(.trailing)
                                .foregroundStyle(.secondary)
                        }
                        Button {
                            testOpenCameraShortcut()
                        } label: {
                            Label("测试跳转原相机", systemImage: "camera.viewfinder")
                        }
                    }
                } header: {
                    Text("原相机悬浮窗与快捷跳转")
                } footer: {
                    Text("一键跳转配置（10秒完成）：打开 iPhone「快捷指令」App → 点右上角「+」→ 添加操作「打开 App」并选「相机」→ 顶部重命名为「\(settings.cameraShortcutName.isEmpty ? "打开相机" : settings.cameraShortcutName)」。之后点「悬浮提词」即自动切进原相机。")
                }

                Section {
                    SliderRow(title: "倾斜灵敏度", value: $settings.tiltSensitivity, range: 0.4...2, step: 0.1) {
                        String(format: "%.1f×", $0)
                    }
                    Toggle("反转倾斜方向", isOn: $settings.tiltReversed)
                    Toggle("语音跟读时允许倾斜微调", isOn: $settings.tiltInVoice)
                } header: {
                    Text("体感倾斜（可选）")
                }
            }
            .navigationTitle("提词设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func testOpenCameraShortcut() {
        let name = settings.cameraShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "shortcuts://run-shortcut?name=\(encoded)") else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}

private struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let label: (Double) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(label(value))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: $value, in: range, step: step)
        }
        .padding(.vertical, 2)
    }
}

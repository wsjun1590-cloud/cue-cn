import SwiftUI

/// Owns the engine for the life of the prompter screen.
final class PrompterSession: ObservableObject {
    let engine: PrompterEngine
    @Published var showSettings = false

    init(script: Script) {
        engine = PrompterEngine(script: script)
    }
}

struct PrompterView: View {
    let script: Script
    var onSwitchToBuiltInCamera: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(ScriptStore.self) private var store
    @StateObject private var session: PrompterSession

    init(script: Script, onSwitchToBuiltInCamera: (() -> Void)? = nil) {
        self.script = script
        self.onSwitchToBuiltInCamera = onSwitchToBuiltInCamera
        _session = StateObject(wrappedValue: PrompterSession(script: script))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PrompterScreen(
                engine: session.engine,
                showSettings: $session.showSettings,
                onRename: rename,
                onSwitchToBuiltInCamera: onSwitchToBuiltInCamera == nil ? nil : {
                    session.engine.stop()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        onSwitchToBuiltInCamera?()
                    }
                }
            ) {
                close()
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .onAppear { session.engine.start() }
        .onDisappear { session.engine.stop() }
        .sheet(isPresented: $session.showSettings, onDismiss: {
            session.engine.refreshNow()
        }) {
            SettingsView()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }

    private func rename(_ title: String) {
        session.engine.title = title
        if var s = store.script(script.id) {
            s.title = title
            store.update(s)
        }
    }

    private func close() {
        let engine = session.engine
        engine.stop()
        if var s = store.script(script.id), s.pointsLayout != engine.pointsLayout {
            s.pointsLayout = engine.pointsLayout
            store.update(s)
        }
        dismiss()
    }
}

private struct PrompterScreen: View {
    @Bindable var engine: PrompterEngine
    @Binding var showSettings: Bool
    let onRename: (String) -> Void
    let onSwitchToBuiltInCamera: (() -> Void)?
    let onClose: () -> Void
    @State private var renaming = false
    @Bindable private var settings = PrompterSettings.shared

    var body: some View {
        VStack(spacing: 12) {
            header

            VStack(spacing: 10) {
                PrompterCanvas(engine: engine)
                    .aspectRatio(engine.canvasAspect, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                    )
                status
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 4)
            .layoutPriority(-1)

            quickControls

            transport

            bottomBar
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .dynamicTypeSize(.xSmall ... .xLarge)
        .sensoryFeedback(.selection, trigger: settings.mode)
        .sensoryFeedback(.selection, trigger: settings.shape)
        .sensoryFeedback(.selection, trigger: settings.fontSizePreset)
        .sensoryFeedback(.selection, trigger: settings.scrollSpeedPreset)
    }

    // MARK: Quick 3-level controls (Font size 3 levels + Speed 3 levels + Voice/Auto switch)

    private var quickControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                // Mode switch: Voice Scroll vs Constant Auto Scroll
                HStack(spacing: 4) {
                    ModePillButton(
                        title: "语音跟读",
                        systemName: "waveform",
                        selected: engine.mode == .voice
                    ) {
                        settings.mode = .voice
                        engine.mode = .voice
                    }
                    ModePillButton(
                        title: "匀速滚屏",
                        systemName: "arrow.down.to.line",
                        selected: engine.mode == .auto
                    ) {
                        settings.mode = .auto
                        engine.mode = .auto
                    }
                }
                .padding(3)
                .background(.white.opacity(0.1), in: Capsule())

                Spacer(minLength: 4)

                // 4-level Font Size preset: 小 / 中 / 大 / 特
                PresetStrip(
                    label: "字",
                    options: FontSizePreset.allCases.map { ($0, $0.title) },
                    selection: Binding(
                        get: { settings.fontSizePreset },
                        set: {
                            settings.fontSizePreset = $0
                            engine.refreshNow()
                        }
                    )
                )
            }

            if engine.mode == .auto && engine.pointsLayout != .only {
                HStack(spacing: 8) {
                    Text("滚屏速度")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    PresetStrip(
                        label: nil,
                        options: ScrollSpeedPreset.allCases.map { ($0, $0.title) },
                        selection: Binding(
                            get: { settings.scrollSpeedPreset },
                            set: { settings.scrollSpeedPreset = $0 }
                        )
                    )
                    Text(settings.scrollSpeedPreset.subtitle)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 74, alignment: .trailing)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.white.opacity(0.08), in: Capsule())
            }
        }
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                Button {
                    showSettings = true
                } label: {
                    BarItem(systemName: "gearshape", title: "设置")
                }
                .barSlot()

                if let onSwitchToBuiltInCamera {
                    Button {
                        onSwitchToBuiltInCamera()
                    } label: {
                        BarItem(systemName: "video.fill", title: "4K直拍")
                    }
                    .barSlot()
                }

                Menu {
                    Picker("悬浮窗形态", selection: $settings.shape) {
                        Label("贴镜头窄条（推荐）", systemImage: "rectangle.compress.vertical").tag(WindowShape.ticker)
                        Label("竖屏标准", systemImage: "iphone").tag(WindowShape.upright)
                        Label("横屏侧栏", systemImage: "iphone.landscape").tag(WindowShape.landscape)
                    }
                } label: {
                    BarItem(systemName: shapeIcon(settings.shape), title: settings.shape.shortTitle)
                }
                .barSlot()

                if !engine.points.isEmpty {
                    Menu {
                        Picker("提词要点", selection: $engine.pointsLayout) {
                            Label("纯文稿", systemImage: "text.alignleft").tag(PointsLayout.off)
                            Label("文稿+要点", systemImage: "text.badge.star").tag(PointsLayout.pinned)
                            Label("仅要点", systemImage: "list.bullet").tag(PointsLayout.only)
                        }
                    } label: {
                        BarItem(systemName: "list.bullet", title: "要点")
                    }
                    .barSlot()
                }

                Menu {
                    Picker("识别语言", selection: $settings.language) {
                        ForEach(SpeechLanguage.allCases) { lang in
                            Text(lang.title).tag(lang)
                        }
                    }
                } label: {
                    BarItem(systemName: "globe", title: settings.language == .chinese ? "中文" : "EN")
                }
                .barSlot()
            }
            .padding(.horizontal, 4)
            .frame(height: 62)
            .background(.white.opacity(0.13), in: Capsule())

            floatButton
        }
    }

    private func shapeIcon(_ shape: WindowShape) -> String {
        switch shape {
        case .ticker: return "rectangle.compress.vertical"
        case .upright: return "iphone"
        case .landscape: return "iphone.landscape"
        }
    }

    private var floatButton: some View {
        Button {
            engine.float()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: engine.isFloating ? "pip.exit" : "pip.enter")
                    .font(.system(size: 20, weight: .bold))
                    .frame(width: 30, height: 24)
                Text(engine.isFloating ? "收回" : "悬浮提词")
                    .font(.caption2.weight(.bold))
            }
            .foregroundStyle(.black)
            .frame(width: Self.cornerWidth, height: 62)
            .background(Color.cueAccent, in: Capsule())
        }
        .opacity(!engine.canFloat && !engine.isFloating ? 0.45 : 1)
        .disabled(!engine.canFloat && !engine.isFloating)
        .accessibilityLabel(engine.isFloating ? "收回悬浮窗" : "开启原相机悬浮提词")
    }

    private static let cornerWidth: CGFloat = 86

    // MARK: Header & status

    private var header: some View {
        HStack {
            CircleButton(systemName: "xmark", label: "关闭", action: onClose)
                .frame(width: 48, alignment: .leading)
            Spacer()
            Button {
                renaming = true
            } label: {
                HStack(spacing: 5) {
                    Text(engine.title)
                        .font(.headline)
                        .lineLimit(1)
                    Image(systemName: "pencil")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .renameAlert(isPresented: $renaming, current: engine.title, onRename: onRename)
            Spacer()
            Text(engine.pointsLayout == .only ? "" : "\(engine.progressPercent)%")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
                .contentTransition(.numericText())
        }
        .padding(.top, 4)
    }

    private var status: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
                .scaleEffect(engine.hearing ? 1.35 : 1)
                .animation(.easeOut(duration: 0.2), value: engine.hearing)
            Text(statusText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Transport

    private var transport: some View {
        let pointsOnly = engine.pointsLayout == .only
        let showsLevel = engine.mode == .tilt
        return HStack(alignment: .top, spacing: 0) {
            HStack(alignment: .top, spacing: 4) {
                if !pointsOnly {
                    ControlButton(systemName: "arrow.counterclockwise", title: "从头") { engine.restart() }
                }
                ControlButton(systemName: "backward.fill", title: pointsOnly ? "上要点" : "上一句") {
                    pointsOnly ? engine.previousPoint() : engine.backSentence()
                }
                ControlButton(systemName: "forward.fill", title: pointsOnly ? "下要点" : "下一句") {
                    pointsOnly ? engine.nextPoint() : engine.nextSentence()
                }
                if showsLevel {
                    ControlButton(systemName: "level", title: "校准") { engine.recenterTilt() }
                }
            }

            Spacer(minLength: 8)

            Button {
                engine.togglePause()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: engine.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(width: 70, height: 70)
                        .background(Color.white, in: Circle())
                        .contentTransition(.symbolEffect(.replace))
                    Text(engine.isPaused ? "继续" : "暂停")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .frame(width: Self.cornerWidth)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(engine.isPaused ? "继续滚动" : "暂停滚动")
        }
        .sensoryFeedback(.selection, trigger: engine.isPaused)
    }

    private var statusColor: Color {
        if engine.problem != nil && engine.mode == .voice { return .orange }
        if engine.isPaused { return .gray }
        switch engine.mode {
        case .voice:
            if engine.isAdLibbing { return .cyan }
            return engine.hearing ? .green : .green.opacity(0.55)
        case .tilt, .auto: return .cueAccent
        }
    }

    private var statusText: String {
        if let p = engine.problem, engine.mode == .voice { return p }
        if !PiPController.isSupported { return "当前设备不支持画中画悬浮窗" }
        if engine.isFloating {
            return settings.shape == .landscape
                ? "已悬浮 · 打开原相机，把窄条拖到镜头一侧"
                : "已悬浮 · 打开原相机，把窄条拖到灵动岛正下方"
        }
        if engine.isPaused { return "已暂停 · 轻点画布或右下角继续" }
        switch engine.mode {
        case .voice:
            if engine.isAdLibbing { return "即兴发挥中 · 停在当前位，念回对应句自动续跟" }
            return engine.hearing ? "语音跟读中 · 轻点画布可暂停" : "开口即跟读 · 点「悬浮提词」切原相机开拍"
        case .tilt: return "倾斜手机滚动 · 轻点画布可暂停"
        case .auto: return "匀速滚屏（\(settings.scrollSpeedPreset.subtitle)）· 轻点画布可暂停"
        }
    }
}

private struct ModePillButton: View {
    let title: String
    let systemName: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemName)
                    .font(.caption.weight(.bold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .foregroundStyle(selected ? .black : .white.opacity(0.85))
            .background(selected ? Color.cueAccent : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct PresetStrip<T: Hashable>: View {
    let label: String?
    let options: [(T, String)]
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 2) {
            if let label {
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 5)
                    .padding(.trailing, 1)
            }
            ForEach(Array(options.enumerated()), id: \.offset) { _, opt in
                let isSelected = selection == opt.0
                Button {
                    selection = opt.0
                } label: {
                    Text(opt.1)
                        .font(.caption.weight(.bold))
                        .frame(minWidth: 24, minHeight: 28)
                        .padding(.horizontal, 2)
                        .foregroundStyle(isSelected ? .black : .white)
                        .background(isSelected ? Color.white : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(.white.opacity(0.1), in: Capsule())
    }
}

private struct BarItem: View {
    let systemName: String
    let title: String

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: systemName)
                .font(.system(size: 19, weight: .medium))
                .frame(width: 28, height: 24)
            Text(title)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}

private extension View {
    func barSlot() -> some View {
        self
            .buttonStyle(.plain)
            .menuStyle(.button)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CircleButton: View {
    let systemName: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(.white.opacity(0.14), in: Circle())
        }
        .accessibilityLabel(label)
    }
}

private struct ControlButton: View {
    let systemName: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemName)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 50, height: 50)
                    .background(.white.opacity(0.13), in: Circle())
                    .frame(width: 58, height: 70)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

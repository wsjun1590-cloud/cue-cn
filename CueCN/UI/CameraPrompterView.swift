import AVFoundation
import SwiftUI
import UIKit

final class CameraPrompterSession: ObservableObject {
    let engine: PrompterEngine
    let recorder = CameraRecorder()
    @Published var showSettings = false

    init(script: Script) {
        engine = PrompterEngine(script: script)
    }
}

/// Built-in native 4K 60fps Rec.709 SDR camera with a freely draggable, resizable,
/// translucent teleprompter overlay and unified zero-conflict Voice Scroll.
struct CameraPrompterView: View {
    let script: Script
    let onSwitchToPiP: () -> Void
    let onCloseAll: () -> Void

    @Environment(ScriptStore.self) private var store
    @StateObject private var session: CameraPrompterSession
    @Bindable private var settings = PrompterSettings.shared

    @State private var dragDelta: CGSize = .zero
    @State private var resizeDelta: CGSize = .zero
    @State private var focusPoint: CGPoint?
    @State private var countdownRemaining: Int = 0
    @State private var countdownTask: Task<Void, Never>?
    @State private var permissionDenied = false
    @State private var micWarning: String?
    @State private var started = false

    init(script: Script, onSwitchToPiP: @escaping () -> Void, onCloseAll: @escaping () -> Void) {
        self.script = script
        self.onSwitchToPiP = onSwitchToPiP
        self.onCloseAll = onCloseAll
        _session = StateObject(wrappedValue: CameraPrompterSession(script: script))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                // 1. Live native 4K camera preview
                CameraPreviewView(
                    session: session.recorder.session,
                    onFocus: { viewPt, devicePt in
                        session.recorder.focus(at: devicePt)
                        showFocusReticle(at: viewPt)
                    },
                    onPinchZoom: { factor in
                        session.recorder.setZoom(factor)
                    },
                    currentZoom: { session.recorder.zoomFactor }
                )
                .ignoresSafeArea()

                // Tap-to-focus yellow reticle
                if let pt = focusPoint {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.cueAccent, lineWidth: 1.8)
                        .frame(width: 68, height: 68)
                        .position(pt)
                        .allowsHitTesting(false)
                }

                // 2. Freely draggable & resizable translucent teleprompter box
                floatingTeleprompterBox(in: geo)

                // 3. Top & bottom compact camera HUD
                VStack(spacing: 0) {
                    topBar
                        .padding(.top, max(8, geo.safeAreaInsets.top + 2))
                        .padding(.horizontal, 12)

                    if let err = session.recorder.errorMessage ?? micWarning ?? (session.engine.mode == .voice ? session.engine.problem : nil) {
                        Text(err)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.orange.opacity(0.9), in: Capsule())
                            .padding(.top, 8)
                    }

                    if session.recorder.isSaving {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                            Text("正在保存到系统相册…")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.72), in: Capsule())
                        .padding(.top, 8)
                    } else if let toast = session.recorder.saveToast {
                        Label(toast, systemImage: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.green.opacity(0.9), in: Capsule())
                            .padding(.top, 8)
                    }

                    Spacer()

                    bottomDock
                        .padding(.horizontal, 12)
                        .padding(.bottom, max(10, geo.safeAreaInsets.bottom + 4))
                }
                .ignoresSafeArea(edges: [.top, .bottom])

                // 4. Optional 3-2-1 countdown overlay
                if countdownRemaining > 0 {
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                        VStack(spacing: 12) {
                            Text("\(countdownRemaining)")
                                .font(.system(size: 112, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.cueAccent)
                            Text("轻点屏幕取消")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    .onTapGesture { cancelCountdown() }
                }

                // 5. Camera permission guidance overlay
                if permissionDenied {
                    VStack(spacing: 14) {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(Color.cueAccent)
                        Text("需要相机与麦克风权限")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("请在 iPhone「设置 → 灵动提词」开启相机与麦克风权限，或先切换画中画模式配合苹果原相机使用。")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        HStack(spacing: 12) {
                            Button("去设置") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.cueAccent)
                            .foregroundStyle(.black)

                            Button("改用画中画") {
                                switchToPiP()
                            }
                            .buttonStyle(.bordered)
                            .foregroundStyle(.white)
                        }
                    }
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .padding(24)
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .onAppear { startSessionIfNeeded() }
        .onDisappear { tearDownSession() }
        .onChange(of: settings.cameraQuality) { _, q in session.recorder.setQuality(q) }
        .onChange(of: settings.cameraCodec) { _, c in session.recorder.setCodec(c) }
        .onChange(of: settings.mirrorFrontCamera) { _, m in session.recorder.setMirrorFront(m) }
        .onChange(of: settings.overlayOpacity) { _, op in
            session.engine.backgroundAlpha = CGFloat(op)
            session.engine.refreshNow()
        }
        .sheet(isPresented: $session.showSettings, onDismiss: {
            session.engine.refreshNow()
        }) {
            SettingsView()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sensoryFeedback(.selection, trigger: settings.mode)
        .sensoryFeedback(.selection, trigger: settings.fontSizePreset)
        .sensoryFeedback(.selection, trigger: settings.scrollSpeedPreset)
    }

    // MARK: - Freely Draggable & Resizable Floating Teleprompter Overlay

    @ViewBuilder
    private func floatingTeleprompterBox(in geo: GeometryProxy) -> some View {
        let screenW = max(300, geo.size.width)
        let screenH = max(500, geo.size.height)
        let handleH: CGFloat = 30
        let topReserved = max(geo.safeAreaInsets.top + 52, 60)
        let bottomReserved = max(geo.safeAreaInsets.bottom + (session.engine.mode == .auto ? 196 : 162), 170)
        let maxBoxH = max(130, min(screenH * 0.62, screenH - topReserved - bottomReserved - handleH))

        let baseW = screenW * CGFloat(settings.overlayWidthFrac)
        let boxW = max(210, min(screenW - 16, baseW + resizeDelta.width))
        let baseH = CGFloat(settings.overlayHeight)
        let boxH = max(110, min(maxBoxH, baseH + resizeDelta.height))
        let totalH = boxH + handleH

        let minX = boxW / 2 + 8
        let maxX = max(minX, screenW - boxW / 2 - 8)
        let minY = topReserved + totalH / 2
        let maxY = max(minY, screenH - bottomReserved - totalH / 2)

        let rawX = screenW * CGFloat(settings.overlayCenterX) + dragDelta.width
        let rawY = screenH * CGFloat(settings.overlayCenterY) + dragDelta.height
        let cx = max(minX, min(maxX, rawX))
        let cy = max(minY, min(maxY, rawY))

        let targetSize = CGSize(width: boxW.rounded(), height: boxH.rounded())

        VStack(spacing: 0) {
            // Drag handle bar — drag anywhere here to move freely across the entire screen
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)

                Text(handleStatusText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)

                Spacer(minLength: 4)

                // Quick snap toggle: dead center <-> top under camera
                Button {
                    let isNearCenter = abs(settings.overlayCenterY - 0.45) < 0.08 && abs(settings.overlayCenterX - 0.5) < 0.08
                    settings.overlayCenterX = 0.5
                    settings.overlayCenterY = isNearCenter ? 0.24 : 0.45
                } label: {
                    Text(abs(settings.overlayCenterY - 0.45) < 0.08 ? "贴顶" : "居中")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.cueAccent, in: Capsule())
                }
                .buttonStyle(.plain)

                // Quick opacity cycle: 半透 / 适中 / 纯黑
                Button {
                    cycleOpacity()
                } label: {
                    Text(opacityLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .frame(height: handleH)
            .background(Color.black.opacity(min(0.92, settings.overlayOpacity + 0.16)))
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                let isNearCenter = abs(settings.overlayCenterY - 0.45) < 0.08 && abs(settings.overlayCenterX - 0.5) < 0.08
                settings.overlayCenterX = 0.5
                settings.overlayCenterY = isNearCenter ? 0.24 : 0.45
            }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        dragDelta = value.translation
                    }
                    .onEnded { value in
                        let finalX = max(minX, min(maxX, screenW * CGFloat(settings.overlayCenterX) + value.translation.width))
                        let finalY = max(minY, min(maxY, screenH * CGFloat(settings.overlayCenterY) + value.translation.height))
                        settings.overlayCenterX = Double(finalX / screenW)
                        settings.overlayCenterY = Double(finalY / screenH)
                        dragDelta = .zero
                    }
            )

            // Main teleprompter canvas (tap to pause/resume, vertical drag to scroll text)
            ZStack(alignment: .bottomTrailing) {
                PrompterCanvas(engine: session.engine, includePiPSource: false)
                    .frame(width: boxW, height: boxH)

                // Bottom-right corner resize grip
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 28, height: 28)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                resizeDelta = value.translation
                                let w = max(210, min(screenW - 16, baseW + value.translation.width))
                                let h = max(110, min(maxBoxH, baseH + value.translation.height))
                                syncCanvasSize(CGSize(width: w.rounded(), height: h.rounded()))
                            }
                            .onEnded { value in
                                let w = max(210, min(screenW - 16, baseW + value.translation.width))
                                let h = max(110, min(maxBoxH, baseH + value.translation.height))
                                settings.overlayWidthFrac = Double(w / screenW)
                                settings.overlayHeight = Double(h)
                                resizeDelta = .zero
                                syncCanvasSize(CGSize(width: w.rounded(), height: h.rounded()))
                            }
                    )
            }
        }
        .frame(width: boxW, height: totalH)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(session.recorder.isRecording ? 0.12 : 0.24), lineWidth: 1)
        )
        .position(x: cx, y: cy)
        .onAppear { syncCanvasSize(targetSize) }
        .onChange(of: targetSize) { _, newSize in syncCanvasSize(newSize) }
    }

    private func syncCanvasSize(_ size: CGSize) {
        if session.engine.customCanvasSize != size {
            session.engine.customCanvasSize = size
            session.engine.backgroundAlpha = CGFloat(settings.overlayOpacity)
            session.engine.refreshNow()
        }
    }

    // MARK: - Top Camera Bar

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                closeAll()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .disabled(session.recorder.isRecording || session.recorder.isSaving)
            .opacity((session.recorder.isRecording || session.recorder.isSaving) ? 0.4 : 1)

            // Resolution/FPS selector (locked during recording)
            Menu {
                Picker("分辨率与帧率", selection: $settings.cameraQuality) {
                    ForEach(CameraQuality.allCases) { q in
                        Text("\(q.title) · SDR").tag(q)
                    }
                }
                Picker("编码格式", selection: $settings.cameraCodec) {
                    ForEach(CameraCodec.allCases) { c in
                        Text(c.title).tag(c)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(session.recorder.activeFormatLabel)
                        .font(.caption2.weight(.bold).monospacedDigit())
                    Text(session.recorder.activeCodecLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.cueAccent)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(.black.opacity(0.55), in: Capsule())
            }
            .disabled(session.recorder.isRecording)

            Spacer(minLength: 4)

            if session.recorder.isRecording {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)
                    Text(formattedDuration(session.recorder.recordingSeconds))
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(.red.opacity(0.32), in: Capsule())
            } else {
                // Countdown toggle: 0s / 3s
                Button {
                    settings.cameraCountdown = settings.cameraCountdown == 0 ? 3 : 0
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "timer")
                            .font(.caption2.weight(.bold))
                        Text(settings.cameraCountdown == 0 ? "即时" : "3秒")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(settings.cameraCountdown > 0 ? .black : .white)
                    .padding(.horizontal, 9)
                    .frame(height: 32)
                    .background(settings.cameraCountdown > 0 ? Color.cueAccent : Color.black.opacity(0.55), in: Capsule())
                }
                .buttonStyle(.plain)

                // Switch to PiP over Apple Native Camera mode
                Button {
                    switchToPiP()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "pip.enter")
                            .font(.caption2.weight(.bold))
                        Text("画中画")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .frame(height: 32)
                    .background(.black.opacity(0.55), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(session.recorder.isSaving)
                .opacity(session.recorder.isSaving ? 0.45 : 1)

                Button {
                    session.showSettings = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.black.opacity(0.55), in: Circle())
                }
            }
        }
    }

    // MARK: - Bottom Control Dock

    private var bottomDock: some View {
        VStack(spacing: 8) {
            // Zoom pills when using rear camera
            if !session.recorder.isFrontCamera && session.recorder.maxZoomFactor >= 2.0 {
                HStack(spacing: 8) {
                    ForEach([1.0, 2.0], id: \.self) { z in
                        let selected = abs(session.recorder.zoomFactor - z) < 0.25
                        Button {
                            session.recorder.setZoom(z)
                        } label: {
                            Text("\(Int(z))x")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(selected ? .black : .white)
                                .frame(width: 32, height: 26)
                                .background(selected ? Color.cueAccent : Color.black.opacity(0.55), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Quick 4-level Font Size (小/中/大/特) + Voice/Constant mode (+ 3-level Speed row when Constant)
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    HStack(spacing: 3) {
                        CameraPill(title: "语音", icon: "waveform", selected: session.engine.mode == .voice) {
                            settings.mode = .voice
                            session.engine.mode = .voice
                            if session.engine.isPaused {
                                session.engine.setPaused(false)
                            }
                        }
                        CameraPill(title: "匀速", icon: "arrow.down.to.line", selected: session.engine.mode == .auto) {
                            settings.mode = .auto
                            session.engine.mode = .auto
                        }
                    }
                    .padding(3)
                    .background(.black.opacity(0.55), in: Capsule())

                    Spacer(minLength: 4)

                    // Font 4 levels: 小 / 中 / 大 / 特
                    CameraPresetBar(
                        prefix: "字",
                        items: FontSizePreset.allCases.map { ($0, $0.title) },
                        selection: Binding(
                            get: { settings.fontSizePreset },
                            set: {
                                settings.fontSizePreset = $0
                                session.engine.refreshNow()
                            }
                        )
                    )
                }

                if session.engine.mode == .auto {
                    HStack(spacing: 8) {
                        Text("滚屏速度")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        Spacer()
                        CameraPresetBar(
                            prefix: "",
                            items: ScrollSpeedPreset.allCases.map { ($0, $0.title) },
                            selection: Binding(
                                get: { settings.scrollSpeedPreset },
                                set: { settings.scrollSpeedPreset = $0 }
                            )
                        )
                        Text(settings.scrollSpeedPreset.subtitle)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.5), in: Capsule())
                }
            }

            // Main shutter row
            HStack {
                CameraRoundButton(systemName: "arrow.counterclockwise", title: "从头") {
                    session.engine.restart()
                }
                Spacer()
                CameraRoundButton(systemName: "backward.fill", title: "上句") {
                    session.engine.backSentence()
                }
                Spacer()

                // Native-style Red Record Shutter Button
                Button {
                    toggleRecord()
                } label: {
                    ZStack {
                        Circle()
                            .stroke(.white, lineWidth: 4)
                            .frame(width: 72, height: 72)
                        if session.recorder.isRecording {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.red)
                                .frame(width: 28, height: 28)
                        } else {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 58, height: 58)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(session.recorder.isRecording ? "停止录制" : "开始录制")

                Spacer()
                CameraRoundButton(
                    systemName: session.engine.isPaused ? "play.fill" : "pause.fill",
                    title: session.engine.isPaused ? "继续" : "暂停"
                ) {
                    session.engine.togglePause()
                }
                Spacer()
                CameraRoundButton(
                    systemName: "arrow.triangle.2.circlepath.camera",
                    title: session.recorder.isFrontCamera ? "后置" : "前置"
                ) {
                    session.recorder.flipCamera()
                }
                .disabled(session.recorder.isRecording)
                .opacity(session.recorder.isRecording ? 0.4 : 1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    // MARK: - Actions & Helpers

    private func startSessionIfNeeded() {
        guard !started else { return }
        started = true
        session.engine.backgroundAlpha = CGFloat(settings.overlayOpacity)
        session.recorder.onAudioSampleBuffer = { [weak engine = session.engine] sb in
            engine?.feedExternalAudio(sb)
        }
        Task { @MainActor in
            let perms = await CameraRecorder.requestPermissions()
            guard started else { return }
            if !perms.camera {
                permissionDenied = true
                return
            }
            if !perms.mic {
                micWarning = "未开启麦克风权限，当前录像无声且暂用匀速滚屏"
                if session.engine.mode == .voice {
                    settings.mode = .auto
                    session.engine.mode = .auto
                }
            } else {
                micWarning = nil
            }
            session.recorder.start(
                front: true,
                quality: settings.cameraQuality,
                codec: settings.cameraCodec,
                mirrorFront: settings.mirrorFrontCamera
            )
            session.engine.start(externalAudio: true)
            // In Constant mode, wait paused until user taps Record or Play so text doesn't run away while framing.
            if session.engine.mode == .auto {
                session.engine.setPaused(true)
            }
        }
    }

    private func tearDownSession() {
        cancelCountdown()
        started = false
        session.recorder.onAudioSampleBuffer = nil
        session.recorder.stop()
        session.engine.stop()
    }

    private func switchToPiP() {
        tearDownSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            onSwitchToPiP()
        }
    }

    private func closeAll() {
        tearDownSession()
        onCloseAll()
    }

    private func toggleRecord() {
        if session.recorder.isRecording {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            session.recorder.stopRecording(saveToPhotos: true)
            if session.engine.mode == .auto && !session.engine.isPaused {
                session.engine.setPaused(true)
            }
            return
        }
        if countdownRemaining > 0 {
            cancelCountdown()
            return
        }
        let secs = settings.cameraCountdown
        if secs > 0 {
            countdownRemaining = secs
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            countdownTask = Task { @MainActor in
                while countdownRemaining > 0 {
                    try? await Task.sleep(for: .seconds(1))
                    if Task.isCancelled { return }
                    countdownRemaining -= 1
                    if countdownRemaining > 0 {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                }
                beginRecordingNow()
            }
        } else {
            beginRecordingNow()
        }
    }

    private func beginRecordingNow() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if session.engine.isPaused {
            session.engine.setPaused(false)
        }
        session.recorder.startRecording()
    }

    private func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownRemaining = 0
    }

    private func showFocusReticle(at pt: CGPoint) {
        focusPoint = pt
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            if focusPoint == pt { focusPoint = nil }
        }
    }

    private func cycleOpacity() {
        if settings.overlayOpacity < 0.56 {
            settings.overlayOpacity = 0.68
        } else if settings.overlayOpacity < 0.82 {
            settings.overlayOpacity = 0.92
        } else {
            settings.overlayOpacity = 0.46
        }
    }

    private var opacityLabel: String {
        if settings.overlayOpacity < 0.56 { return "半透" }
        if settings.overlayOpacity < 0.82 { return "适中" }
        return "纯黑"
    }

    private var statusDotColor: Color {
        if session.engine.isPaused { return .gray }
        if session.engine.mode == .voice {
            if session.engine.isAdLibbing { return .cyan }
            return session.engine.hearing ? .green : .green.opacity(0.6)
        }
        return .cueAccent
    }

    private var handleStatusText: String {
        if session.engine.isPaused { return "已暂停 · 点字继续 · 拖此栏移动" }
        if session.engine.mode == .voice {
            if session.engine.isAdLibbing { return "即兴加词中 · 念回正文自动续跟" }
            return session.engine.hearing ? "语音跟读中 · 拖此栏移动" : "开口即跟读 · 拖此栏移动"
        }
        return "匀速滚屏 · 点字暂停 · 拖此栏移动"
    }

    private func formattedDuration(_ sec: TimeInterval) -> String {
        let total = max(0, Int(sec))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - Live AVCaptureVideoPreviewLayer View

private struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let onFocus: (CGPoint, CGPoint) -> Void
    let onPinchZoom: (CGFloat) -> Void
    let currentZoom: () -> CGFloat

    func makeUIView(context: Context) -> PreviewUIView {
        let v = PreviewUIView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        v.onFocus = onFocus
        v.onPinchZoom = onPinchZoom
        v.currentZoom = currentZoom
        return v
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var onFocus: ((CGPoint, CGPoint) -> Void)?
        var onPinchZoom: ((CGFloat) -> Void)?
        var currentZoom: (() -> CGFloat)?
        private var pinchStartZoom: CGFloat = 1.0

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap(_:))))
            addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:))))
        }

        required init?(coder: NSCoder) { fatalError() }

        @objc private func handleTap(_ g: UITapGestureRecognizer) {
            let pt = g.location(in: self)
            let devicePt = previewLayer.captureDevicePointConverted(fromLayerPoint: pt)
            onFocus?(pt, devicePt)
        }

        @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began:
                pinchStartZoom = currentZoom?() ?? 1.0
            case .changed:
                onPinchZoom?(pinchStartZoom * g.scale)
            default:
                break
            }
        }
    }
}

// MARK: - Compact Camera Control Helpers

private struct CameraPill: View {
    let title: String
    let icon: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.caption2.weight(.bold))
                Text(title)
                    .font(.caption2.weight(.bold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .foregroundStyle(selected ? .black : .white)
            .background(selected ? Color.cueAccent : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct CameraPresetBar<T: Hashable>: View {
    let prefix: String
    let items: [(T, String)]
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 2) {
            if !prefix.isEmpty {
                Text(prefix)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.leading, 5)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                let isSelected = selection == item.0
                Button {
                    selection = item.0
                } label: {
                    Text(item.1)
                        .font(.caption2.weight(.bold))
                        .frame(minWidth: 24, minHeight: 24)
                        .foregroundStyle(isSelected ? .black : .white)
                        .background(isSelected ? Color.white : Color.clear, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(.black.opacity(0.55), in: Capsule())
    }
}

private struct CameraRoundButton: View {
    let systemName: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.16), in: Circle())
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .buttonStyle(.plain)
    }
}

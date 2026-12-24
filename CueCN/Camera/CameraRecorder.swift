import AVFoundation
import CoreMedia
import Foundation
import Observation
import Photos
import QuartzCore
import UIKit

enum CameraQuality: String, CaseIterable, Identifiable, Codable {
    case uhd60, uhd30, hd60
    var id: String { rawValue }
    var title: String {
        switch self {
        case .uhd60: return "4K 60"
        case .uhd30: return "4K 30"
        case .hd60: return "1080p 60"
        }
    }
    var width: Int32 {
        switch self {
        case .uhd60, .uhd30: return 3840
        case .hd60: return 1920
        }
    }
    var height: Int32 {
        switch self {
        case .uhd60, .uhd30: return 2160
        case .hd60: return 1080
        }
    }
    var fps: Int32 {
        switch self {
        case .uhd60, .hd60: return 60
        case .uhd30: return 30
        }
    }
}

enum CameraCodec: String, CaseIterable, Identifiable, Codable {
    case h264, hevc
    var id: String { rawValue }
    var title: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }
    var avCodec: AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return .hevc
        }
    }
}

/// Native hardware 4K 60fps Rec.709 SDR camera engine with unified single-microphone audio output.
///
/// Why AVAssetWriter + AVCaptureVideoDataOutput + AVCaptureAudioDataOutput:
/// - Writes Apple's exact hardware-recommended bitrate/profile (native ISP, optical stabilization,
///   Rec.709 SDR, HDR explicitly OFF) straight to Photos Library with zero re-encoding.
/// - Feeds the exact same live audio `CMSampleBuffer` directly to `SpeechFollower` simultaneously,
///   completely eliminating microphone contention during Voice Scroll.
@Observable
final class CameraRecorder: NSObject {

    private(set) var isRunning = false
    private(set) var isRecording = false
    private(set) var isFrontCamera = true
    private(set) var recordingSeconds: TimeInterval = 0
    private(set) var activeFormatLabel = "4K 60 · SDR"
    private(set) var zoomFactor: CGFloat = 1.0
    private(set) var maxZoomFactor: CGFloat = 5.0
    private(set) var errorMessage: String?
    private(set) var saveToast: String?

    @ObservationIgnored let session = AVCaptureSession()
    @ObservationIgnored var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?

    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "cuecn.camera.session", qos: .userInitiated)
    @ObservationIgnored private let sampleQueue = DispatchQueue(label: "cuecn.camera.samples", qos: .userInteractive)
    @ObservationIgnored private let videoOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored private let audioOutput = AVCaptureAudioDataOutput()

    @ObservationIgnored private var videoDevice: AVCaptureDevice?
    @ObservationIgnored private var videoInput: AVCaptureDeviceInput?
    @ObservationIgnored private var audioInput: AVCaptureDeviceInput?
    @ObservationIgnored private var configured = false

    // AssetWriter state (accessed strictly on sampleQueue)
    @ObservationIgnored private var writer: AVAssetWriter?
    @ObservationIgnored private var videoWriterInput: AVAssetWriterInput?
    @ObservationIgnored private var audioWriterInput: AVAssetWriterInput?
    @ObservationIgnored private var writingActive = false
    @ObservationIgnored private var writerSessionStarted = false
    @ObservationIgnored private var activeOutputURL: URL?
    @ObservationIgnored private var recordStartTime: CFTimeInterval = 0
    @ObservationIgnored private var durationTimer: Timer?
    @ObservationIgnored private var startingRecording = false

    @ObservationIgnored private var currentQuality: CameraQuality = PrompterSettings.shared.cameraQuality
    @ObservationIgnored private var currentCodec: CameraCodec = PrompterSettings.shared.cameraCodec
    @ObservationIgnored private var mirrorFront: Bool = PrompterSettings.shared.mirrorFrontCamera

    // MARK: - Permissions & Lifecycle

    static func requestPermissions() async -> (camera: Bool, mic: Bool) {
        let cam: Bool
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: cam = true
        case .notDetermined: cam = await AVCaptureDevice.requestAccess(for: .video)
        default: cam = false
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        return (cam, mic)
    }

    func start(front: Bool, quality: CameraQuality, codec: CameraCodec, mirrorFront: Bool) {
        self.isFrontCamera = front
        self.currentQuality = quality
        self.currentCodec = codec
        self.mirrorFront = mirrorFront
        self.errorMessage = nil

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureAudioSession()
            self.configureCaptureSession(front: front, quality: quality)
            if !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                self.isRunning = self.session.isRunning
            }
        }
    }

    func stop() {
        durationTimer?.invalidate()
        durationTimer = nil
        if isRecording {
            stopRecording(saveToPhotos: false)
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            DispatchQueue.main.async {
                self.isRunning = false
            }
        }
    }

    func flipCamera() {
        guard !isRecording else { return }
        let nextFront = !isFrontCamera
        isFrontCamera = nextFront
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureCaptureSession(front: nextFront, quality: self.currentQuality)
        }
    }

    func setQuality(_ quality: CameraQuality) {
        guard !isRecording, quality != currentQuality else { return }
        currentQuality = quality
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureCaptureSession(front: self.isFrontCamera, quality: quality)
        }
    }

    func setCodec(_ codec: CameraCodec) {
        guard !isRecording else { return }
        currentCodec = codec
    }

    func setMirrorFront(_ mirror: Bool) {
        mirrorFront = mirror
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let conn = self.videoOutput.connection(with: .video), conn.isVideoMirroringSupported {
                conn.isVideoMirrored = self.isFrontCamera ? mirror : false
            }
        }
    }

    func setZoom(_ factor: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            let upper = min(device.activeFormat.videoMaxZoomFactor, 5.0)
            let clamped = max(1.0, min(factor, upper))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.zoomFactor = clamped
                }
            } catch {}
        }
    }

    func focus(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .continuousAutoExposure
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
                device.unlockForConfiguration()
            } catch {}
        }
    }

    // MARK: - Recording (Native Hardware Bitrate AVAssetWriter → Photos Library)

    func startRecording() {
        guard !isRecording, !startingRecording, isRunning else { return }
        startingRecording = true
        let quality = currentQuality
        let codec = currentCodec
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CueCN_\(Int(Date().timeIntervalSince1970)).mov")
        try? FileManager.default.removeItem(at: url)

        sampleQueue.async { [weak self] in
            guard let self else { return }
            do {
                let assetWriter = try AVAssetWriter(outputURL: url, fileType: .mov)

                // Use Apple's hardware-recommended bitrate & Rec.709 profile for the chosen codec.
                var vSettings = self.videoOutput.recommendedVideoSettings(
                    forVideoCodecType: codec.avCodec,
                    assetWriterOutputFileType: .mov
                ) ?? self.videoOutput.recommendedVideoSettingsForAssetWriter(writingTo: .mov) ?? [:]

                // Ensure explicit Rec.709 SDR color tagging so Windows/Jianying/Douyin match iPhone display.
                if vSettings[AVVideoColorPropertiesKey] == nil {
                    vSettings[AVVideoColorPropertiesKey] = [
                        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                    ]
                }

                let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
                vInput.expectsMediaDataInRealTime = true

                let aSettings = self.audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov)
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
                aInput.expectsMediaDataInRealTime = true

                guard assetWriter.canAdd(vInput), assetWriter.canAdd(aInput) else {
                    throw NSError(domain: "CueCN.Camera", code: 10, userInfo: [NSLocalizedDescriptionKey: "无法初始化硬件录像编码器"])
                }
                assetWriter.add(vInput)
                assetWriter.add(aInput)

                guard assetWriter.startWriting() else {
                    throw assetWriter.error ?? NSError(domain: "CueCN.Camera", code: 11, userInfo: [NSLocalizedDescriptionKey: "录像启动失败"])
                }

                self.writer = assetWriter
                self.videoWriterInput = vInput
                self.audioWriterInput = aInput
                self.activeOutputURL = url
                self.writerSessionStarted = false
                self.writingActive = true

                DispatchQueue.main.async {
                    self.startingRecording = false
                    self.isRecording = true
                    self.recordingSeconds = 0
                    self.recordStartTime = CACurrentMediaTime()
                    self.errorMessage = nil
                    self.durationTimer?.invalidate()
                    self.durationTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                        guard let self, self.isRecording else { return }
                        self.recordingSeconds = CACurrentMediaTime() - self.recordStartTime
                    }
                    CueLog.write("camera record started: \(quality.title) \(codec.title)")
                }
            } catch {
                CueLog.write("camera record start failed: \(error)")
                DispatchQueue.main.async {
                    self.startingRecording = false
                    self.errorMessage = "启动录像失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func stopRecording(saveToPhotos: Bool = true) {
        guard isRecording else { return }
        durationTimer?.invalidate()
        durationTimer = nil
        isRecording = false
        let label = activeFormatLabel

        sampleQueue.async { [weak self] in
            guard let self else { return }
            self.writingActive = false
            let w = self.writer
            let vIn = self.videoWriterInput
            let aIn = self.audioWriterInput
            let url = self.activeOutputURL
            let started = self.writerSessionStarted

            self.writer = nil
            self.videoWriterInput = nil
            self.audioWriterInput = nil
            self.activeOutputURL = nil
            self.writerSessionStarted = false

            guard let w, let url else { return }
            if started && w.status == .writing {
                vIn?.markAsFinished()
                aIn?.markAsFinished()
                w.finishWriting { [weak self] in
                    if saveToPhotos && w.status == .completed {
                        self?.saveVideoToPhotos(url: url, formatLabel: label)
                    } else {
                        try? FileManager.default.removeItem(at: url)
                        if let err = w.error {
                            DispatchQueue.main.async {
                                self?.errorMessage = "录像保存失败：\(err.localizedDescription)"
                            }
                        }
                    }
                }
            } else {
                w.cancelWriting()
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func saveVideoToPhotos(url: URL, formatLabel: String) {
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                try? FileManager.default.removeItem(at: url)
                await MainActor.run {
                    self.errorMessage = "请在「设置→灵动提词→照片」允许添加到相册"
                }
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                }
                try? FileManager.default.removeItem(at: url)
                await MainActor.run {
                    self.showSaveToast("已保存 \(formatLabel) 到系统相册")
                }
            } catch {
                try? FileManager.default.removeItem(at: url)
                await MainActor.run {
                    self.errorMessage = "写入相册失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func showSaveToast(_ message: String) {
        saveToast = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
            if self?.saveToast == message {
                self?.saveToast = nil
            }
        }
    }

    // MARK: - Session & Native 4K SDR Configuration

    private func configureAudioSession() {
        session.automaticallyConfiguresApplicationAudioSession = false
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playAndRecord, mode: .videoRecording,
                                  options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try? audio.setPreferredSampleRate(48000)
            try? audio.setPreferredIOBufferDuration(0.02)
            try audio.setActive(true)
        } catch {
            CueLog.write("camera audio session error: \(error)")
        }
    }

    private func configureCaptureSession(front: Bool, quality: CameraQuality) {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // Use .inputPriority so we explicitly control exact 4K 60fps Rec.709 SDR format on device.
        session.sessionPreset = .inputPriority

        if let existing = videoInput {
            session.removeInput(existing)
            videoInput = nil
        }

        let position: AVCaptureDevice.Position = front ? .front : .back
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            DispatchQueue.main.async { self.errorMessage = "无法访问摄像头" }
            return
        }

        do {
            let vIn = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(vIn) else {
                DispatchQueue.main.async { self.errorMessage = "无法挂载摄像头输入" }
                return
            }
            session.addInput(vIn)
            videoDevice = device
            videoInput = vIn
        } catch {
            DispatchQueue.main.async { self.errorMessage = "打开摄像头失败：\(error.localizedDescription)" }
            return
        }

        if audioInput == nil, let mic = AVCaptureDevice.default(for: .audio) {
            if let aIn = try? AVCaptureDeviceInput(device: mic), session.canAddInput(aIn) {
                session.addInput(aIn)
                audioInput = aIn
            }
        }

        if !configured {
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            videoOutput.setSampleBufferDelegate(self, queue: sampleQueue)
            if session.canAddOutput(videoOutput) {
                session.addOutput(videoOutput)
            }

            audioOutput.setSampleBufferDelegate(self, queue: sampleQueue)
            if session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
            }
            configured = true
        }

        let applied = applyBestSDRFormat(device: device, quality: quality)

        if let conn = videoOutput.connection(with: .video) {
            if conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }
            if conn.isVideoMirroringSupported {
                conn.isVideoMirrored = front ? mirrorFront : false
            }
            if conn.isVideoStabilizationSupported {
                if device.activeFormat.isVideoStabilizationModeSupported(.cinematicExtended) {
                    conn.preferredVideoStabilizationMode = .cinematicExtended
                } else if device.activeFormat.isVideoStabilizationModeSupported(.cinematic) {
                    conn.preferredVideoStabilizationMode = .cinematic
                } else {
                    conn.preferredVideoStabilizationMode = .auto
                }
            }
        }

        let maxZ = min(device.activeFormat.videoMaxZoomFactor, 5.0)
        DispatchQueue.main.async {
            self.activeFormatLabel = applied
            self.zoomFactor = 1.0
            self.maxZoomFactor = maxZ
        }
    }

    /// Selects the highest-fidelity native SDR (Rec.709, HDR off) format matching target 4K/1080p & FPS.
    private func applyBestSDRFormat(device: AVCaptureDevice, quality: CameraQuality) -> String {
        let targets: [(Int32, Int32, Int32, String)] = {
            switch quality {
            case .uhd60:
                return [(3840, 2160, 60, "4K 60 · SDR"), (3840, 2160, 30, "4K 30 · SDR"), (1920, 1080, 60, "1080p 60 · SDR")]
            case .uhd30:
                return [(3840, 2160, 30, "4K 30 · SDR"), (1920, 1080, 30, "1080p 30 · SDR")]
            case .hd60:
                return [(1920, 1080, 60, "1080p 60 · SDR"), (1920, 1080, 30, "1080p 30 · SDR")]
            }
        }()

        for (tw, th, tfps, label) in targets {
            let candidates = device.formats.filter { fmt in
                let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                guard dims.width == tw && dims.height == th else { return false }
                let sub = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
                let is8Bit = (sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                guard is8Bit else { return false }
                return fmt.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(tfps) - 0.5 }
            }
            // Prefer non-binned full readout + sRGB Rec.709 support + cinematic stabilization.
            let best = candidates.max { a, b in
                func score(_ f: AVCaptureDevice.Format) -> Int {
                    var s = 0
                    if !f.isVideoBinned { s += 20 }
                    if f.supportedColorSpaces.contains(.sRGB) { s += 15 }
                    if f.isVideoStabilizationModeSupported(.cinematicExtended) { s += 10 }
                    if !f.isVideoHDRSupported { s += 5 }
                    return s
                }
                return score(a) < score(b)
            }
            if let chosen = best {
                do {
                    try device.lockForConfiguration()
                    device.activeFormat = chosen
                    device.automaticallyAdjustsVideoHDREnabled = false
                    if chosen.isVideoHDRSupported {
                        device.isVideoHDREnabled = false
                    }
                    if chosen.supportedColorSpaces.contains(.sRGB) {
                        device.activeColorSpace = .sRGB
                    }
                    let frameDur = CMTime(value: 1, timescale: CMTimeScale(tfps))
                    device.activeVideoMinFrameDuration = frameDur
                    device.activeVideoMaxFrameDuration = frameDur
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                    device.unlockForConfiguration()
                    return label
                } catch {
                    CueLog.write("apply format failed: \(error)")
                }
            }
        }
        return quality.title + " · SDR"
    }
}

extension CameraRecorder: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            // 1. Always feed live mic buffer directly to SpeechFollower (zero dual-mic conflict!).
            onAudioSampleBuffer?(sampleBuffer)

            // 2. Simultaneously write native AAC audio into the movie file while recording.
            if writingActive, writerSessionStarted, let w = writer, w.status == .writing,
               let aIn = audioWriterInput, aIn.isReadyForMoreMediaData {
                aIn.append(sampleBuffer)
            }
            return
        }

        // Video sample buffer
        guard writingActive, let w = writer, w.status == .writing, let vIn = videoWriterInput else { return }
        if !writerSessionStarted {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid else { return }
            w.startSession(atSourceTime: pts)
            writerSessionStarted = true
        }
        if vIn.isReadyForMoreMediaData {
            vIn.append(sampleBuffer)
        }
    }
}

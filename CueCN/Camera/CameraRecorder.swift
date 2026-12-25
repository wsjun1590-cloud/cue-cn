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
/// Production-hardened guarantees:
/// - Explicitly locks constant FPS and disables iOS 18+ auto low-light FPS drop + HDR.
/// - Guards all codec/format queries via `availableVideoCodecTypesForAssetWriter` + `canApply(outputSettings:forMediaType:)`.
/// - Auto-saves active recordings safely on phone calls / app backgrounding / session interruptions,
///   and recovers camera preview + audio session cleanly on resume.
/// - Uses a static Photos saver so videos still finish saving to Photos even if the screen closes immediately.
@Observable
final class CameraRecorder: NSObject {

    private(set) var isRunning = false
    private(set) var isRecording = false
    private(set) var isSaving = false
    private(set) var isFrontCamera = true
    private(set) var recordingSeconds: TimeInterval = 0
    private(set) var activeFormatLabel = "4K 60 · SDR"
    private(set) var activeCodecLabel = "HEVC"
    private(set) var zoomFactor: CGFloat = 1.0
    private(set) var maxZoomFactor: CGFloat = 5.0
    private(set) var errorMessage: String?
    private(set) var saveToast: String?

    @ObservationIgnored let session = AVCaptureSession()
    @ObservationIgnored private let audioHandlerLock = NSLock()
    @ObservationIgnored private var _onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    @ObservationIgnored var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)? {
        get {
            audioHandlerLock.lock()
            defer { audioHandlerLock.unlock() }
            return _onAudioSampleBuffer
        }
        set {
            audioHandlerLock.lock()
            _onAudioSampleBuffer = newValue
            audioHandlerLock.unlock()
        }
    }

    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "cuecn.camera.session", qos: .userInitiated)
    @ObservationIgnored private let sampleQueue = DispatchQueue(label: "cuecn.camera.samples", qos: .userInteractive)
    @ObservationIgnored private let videoOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored private let audioOutput = AVCaptureAudioDataOutput()

    @ObservationIgnored private var videoDevice: AVCaptureDevice?
    @ObservationIgnored private var videoInput: AVCaptureDeviceInput?
    @ObservationIgnored private var audioInput: AVCaptureDeviceInput?
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var shouldBeRunning = false
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []

    // AssetWriter & live format state (accessed strictly on sampleQueue)
    @ObservationIgnored private var writer: AVAssetWriter?
    @ObservationIgnored private var videoWriterInput: AVAssetWriterInput?
    @ObservationIgnored private var audioWriterInput: AVAssetWriterInput?
    @ObservationIgnored private var writingActive = false
    @ObservationIgnored private var writerSessionStarted = false
    @ObservationIgnored private var lastVideoPTS: CMTime = .invalid
    @ObservationIgnored private var activeOutputURL: URL?
    @ObservationIgnored private var latestVideoSize: (width: Int, height: Int)?
    @ObservationIgnored private var latestAudioSampleRate: Double = 48000
    @ObservationIgnored private var latestAudioChannels: Int = 1
    @ObservationIgnored private var activeAppliedFPS: Int32 = 60

    @ObservationIgnored private var recordStartTime: CFTimeInterval = 0
    @ObservationIgnored private var durationTimer: Timer?
    @ObservationIgnored private var startingRecording = false

    @ObservationIgnored private var currentQuality: CameraQuality = PrompterSettings.shared.cameraQuality
    @ObservationIgnored private var currentCodec: CameraCodec = PrompterSettings.shared.cameraCodec
    @ObservationIgnored private var mirrorFront: Bool = PrompterSettings.shared.mirrorFrontCamera

    deinit {
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
    }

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
        self.shouldBeRunning = true
        installLifecycleObservers()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureAudioSession()
            self.configureCaptureSession(front: front, quality: quality)
            if self.shouldBeRunning, !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                self.isRunning = self.session.isRunning
            }
        }
    }

    func stop() {
        shouldBeRunning = false
        removeLifecycleObservers()
        durationTimer?.invalidate()
        durationTimer = nil
        if isRecording {
            // Always save any active recording before tearing down so user never loses footage.
            stopRecording(saveToPhotos: true)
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

    private func installLifecycleObservers() {
        guard lifecycleObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        lifecycleObservers = [
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if self.isRecording {
                    CueLog.write("camera auto-saving on willResignActive")
                    self.stopRecording(saveToPhotos: true)
                }
            },
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.shouldBeRunning else { return }
                self.resumeSessionAfterInterruption()
            },
            nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] _ in
                guard let self else { return }
                if self.isRecording {
                    CueLog.write("camera auto-saving on session interruption")
                    self.stopRecording(saveToPhotos: true)
                }
            },
            nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in
                guard let self, self.shouldBeRunning else { return }
                self.resumeSessionAfterInterruption()
            },
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
                guard let self, self.shouldBeRunning,
                      let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .ended {
                    self.resumeSessionAfterInterruption()
                }
            },
        ]
    }

    private func removeLifecycleObservers() {
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
        lifecycleObservers = []
    }

    private func resumeSessionAfterInterruption() {
        sessionQueue.async { [weak self] in
            guard let self, self.shouldBeRunning else { return }
            self.configureAudioSession()
            if !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                self.isRunning = self.session.isRunning
            }
        }
    }

    func flipCamera() {
        guard !isRecording, !startingRecording else { return }
        let nextFront = !isFrontCamera
        isFrontCamera = nextFront
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureCaptureSession(front: nextFront, quality: self.currentQuality)
        }
    }

    func setQuality(_ quality: CameraQuality) {
        guard !isRecording, !startingRecording, quality != currentQuality else { return }
        currentQuality = quality
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureCaptureSession(front: self.isFrontCamera, quality: quality)
        }
    }

    func setCodec(_ codec: CameraCodec) {
        guard !isRecording, !startingRecording else { return }
        currentCodec = codec
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let supported = self.videoOutput.availableVideoCodecTypesForAssetWriter(writingTo: .mov)
            let label = supported.contains(codec.avCodec)
                ? codec.title
                : (supported.contains(.hevc) ? "HEVC" : "H.264")
            DispatchQueue.main.async {
                self.activeCodecLabel = label
            }
        }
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

    // MARK: - Recording (Crash-Proof Hardware Bitrate AVAssetWriter → Photos Library)

    func startRecording() {
        guard !isRecording, !startingRecording, isRunning, shouldBeRunning else { return }
        if let freeBytes = Self.availableDiskBytes(), freeBytes < 250_000_000 {
            errorMessage = "手机剩余空间不足（低于 250MB），请先清理空间再录制 4K 视频"
            return
        }
        startingRecording = true
        let quality = currentQuality
        let codec = currentCodec
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CueCN_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6)).mov")
        try? FileManager.default.removeItem(at: url)

        sampleQueue.async { [weak self] in
            guard let self else { return }
            guard self.shouldBeRunning else {
                DispatchQueue.main.async { self.startingRecording = false }
                return
            }
            do {
                let assetWriter = try AVAssetWriter(outputURL: url, fileType: .mov)

                guard let vSettings = self.safeVideoSettings(for: assetWriter, preferredCodec: codec, quality: quality) else {
                    throw NSError(domain: "CueCN.Camera", code: 10, userInfo: [NSLocalizedDescriptionKey: "当前画面规格暂无法初始化编码器，请重试"])
                }

                let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
                vInput.expectsMediaDataInRealTime = true
                guard assetWriter.canAdd(vInput) else {
                    throw NSError(domain: "CueCN.Camera", code: 11, userInfo: [NSLocalizedDescriptionKey: "无法挂载视频录像轨"])
                }
                assetWriter.add(vInput)

                var aInput: AVAssetWriterInput? = nil
                if self.audioInput != nil, let aSettings = self.safeAudioSettings(for: assetWriter) {
                    let candidate = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
                    candidate.expectsMediaDataInRealTime = true
                    if assetWriter.canAdd(candidate) {
                        assetWriter.add(candidate)
                        aInput = candidate
                    }
                }

                guard assetWriter.startWriting() else {
                    throw assetWriter.error ?? NSError(domain: "CueCN.Camera", code: 12, userInfo: [NSLocalizedDescriptionKey: "录像写入器启动失败"])
                }

                self.writer = assetWriter
                self.videoWriterInput = vInput
                self.audioWriterInput = aInput
                self.activeOutputURL = url
                self.writerSessionStarted = false
                self.lastVideoPTS = .invalid
                self.writingActive = true

                let usedCodec = (vSettings[AVVideoCodecKey] as? String) ?? codec.avCodec.rawValue
                let codecTag = usedCodec == AVVideoCodecType.hevc.rawValue ? "HEVC" : "H.264"

                DispatchQueue.main.async {
                    self.startingRecording = false
                    guard self.shouldBeRunning else {
                        // View closed or interrupted while writer was spinning up — clean up safely.
                        self.sampleQueue.async {
                            self.writingActive = false
                            self.writer?.cancelWriting()
                            self.writer = nil
                            self.videoWriterInput = nil
                            self.audioWriterInput = nil
                            self.activeOutputURL = nil
                            self.writerSessionStarted = false
                            try? FileManager.default.removeItem(at: url)
                        }
                        return
                    }
                    self.isRecording = true
                    self.activeCodecLabel = codecTag
                    self.recordingSeconds = 0
                    self.recordStartTime = CACurrentMediaTime()
                    self.errorMessage = nil
                    self.durationTimer?.invalidate()
                    self.durationTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                        guard let self, self.isRecording else { return }
                        self.recordingSeconds = CACurrentMediaTime() - self.recordStartTime
                    }
                    CueLog.write("camera record started: \(quality.title) \(codecTag)")
                }
            } catch {
                CueLog.write("camera record start failed: \(error)")
                try? FileManager.default.removeItem(at: url)
                DispatchQueue.main.async {
                    self.startingRecording = false
                    self.errorMessage = "启动录像失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private static func availableDiskBytes() -> Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private func safeVideoSettings(for writer: AVAssetWriter, preferredCodec: CameraCodec, quality: CameraQuality) -> [String: Any]? {
        let supported = videoOutput.availableVideoCodecTypesForAssetWriter(writingTo: .mov)

        if supported.contains(preferredCodec.avCodec),
           let rec = videoOutput.recommendedVideoSettings(forVideoCodecType: preferredCodec.avCodec, assetWriterOutputFileType: .mov),
           let fitted = alignDimensionsIfNeeded(rec, writer: writer) {
            return fitted
        }

        if let recDefault = videoOutput.recommendedVideoSettingsForAssetWriter(writingTo: .mov),
           let fitted = alignDimensionsIfNeeded(recDefault, writer: writer) {
            return fitted
        }

        let w = latestVideoSize?.width ?? Int(quality.height)
        let h = latestVideoSize?.height ?? Int(quality.width)
        let chosenCodec: AVVideoCodecType = supported.contains(preferredCodec.avCodec)
            ? preferredCodec.avCodec
            : (supported.contains(.hevc) ? .hevc : .h264)
        let is4K = max(w, h) >= 3000
        let effectiveFPS = max(24, Int(activeAppliedFPS))
        let bitrate = is4K ? (effectiveFPS >= 60 ? 48_000_000 : 32_000_000) : 16_000_000

        let manual: [String: Any] = [
            AVVideoCodecKey: chosenCodec.rawValue,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: effectiveFPS,
            ],
        ]
        if writer.canApply(outputSettings: manual, forMediaType: .video) {
            return manual
        }

        let minimal: [String: Any] = [
            AVVideoCodecKey: chosenCodec.rawValue,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
        ]
        return writer.canApply(outputSettings: minimal, forMediaType: .video) ? minimal : nil
    }

    private func isCompleteVideoSettings(_ dict: [String: Any]) -> Bool {
        dict[AVVideoCodecKey] != nil && dict[AVVideoWidthKey] != nil && dict[AVVideoHeightKey] != nil
    }

    private func alignDimensionsIfNeeded(_ dict: [String: Any], writer: AVAssetWriter) -> [String: Any]? {
        guard isCompleteVideoSettings(dict) else { return nil }
        if let live = latestVideoSize,
           let rw = dict[AVVideoWidthKey] as? Int,
           let rh = dict[AVVideoHeightKey] as? Int,
           (rw != live.width || rh != live.height) {
            var adjusted = dict
            adjusted[AVVideoWidthKey] = live.width
            adjusted[AVVideoHeightKey] = live.height
            if writer.canApply(outputSettings: adjusted, forMediaType: .video) {
                return adjusted
            }
        }
        return writer.canApply(outputSettings: dict, forMediaType: .video) ? dict : nil
    }

    private func safeAudioSettings(for writer: AVAssetWriter) -> [String: Any]? {
        if let rec = audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov),
           !rec.isEmpty,
           writer.canApply(outputSettings: rec, forMediaType: .audio) {
            return rec
        }
        let sampleRate = latestAudioSampleRate > 0 ? latestAudioSampleRate : 48000
        let channels = max(1, min(2, latestAudioChannels))
        let manual: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: channels >= 2 ? 192_000 : 128_000,
        ]
        if writer.canApply(outputSettings: manual, forMediaType: .audio) {
            return manual
        }
        let minimal: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000,
        ]
        return writer.canApply(outputSettings: minimal, forMediaType: .audio) ? minimal : nil
    }

    func stopRecording(saveToPhotos: Bool = true) {
        guard isRecording else { return }
        durationTimer?.invalidate()
        durationTimer = nil
        isRecording = false
        if saveToPhotos { isSaving = true }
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

            guard let w, let url else {
                DispatchQueue.main.async { self.isSaving = false }
                return
            }
            if started && w.status == .writing {
                vIn?.markAsFinished()
                aIn?.markAsFinished()
                w.finishWriting { [weak self] in
                    if saveToPhotos && w.status == .completed {
                        Self.persistToPhotosLibrary(url: url, formatLabel: label) { result in
                            DispatchQueue.main.async {
                                self?.isSaving = false
                                switch result {
                                case .success(let msg):
                                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                                    self?.showSaveToast(msg)
                                case .failure(let err):
                                    self?.errorMessage = err.localizedDescription
                                }
                            }
                        }
                    } else {
                        try? FileManager.default.removeItem(at: url)
                        DispatchQueue.main.async {
                            self?.isSaving = false
                            if let err = w.error {
                                self?.errorMessage = "录像保存失败：\(err.localizedDescription)"
                            }
                        }
                    }
                }
            } else {
                w.cancelWriting()
                try? FileManager.default.removeItem(at: url)
                DispatchQueue.main.async { self.isSaving = false }
            }
        }
    }

    /// Static saver so finalizing footage still writes to Photos even if the view dismisses immediately.
    private static func persistToPhotosLibrary(url: URL, formatLabel: String, completion: @escaping (Result<String, Error>) -> Void) {
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                try? FileManager.default.removeItem(at: url)
                completion(.failure(NSError(domain: "CueCN.Photos", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: "请在「设置→灵动提词→照片」允许添加到相册"])))
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                }
                try? FileManager.default.removeItem(at: url)
                completion(.success("已保存 \(formatLabel) 到系统相册"))
            } catch {
                try? FileManager.default.removeItem(at: url)
                completion(.failure(NSError(domain: "CueCN.Photos", code: 2,
                                            userInfo: [NSLocalizedDescriptionKey: "写入相册失败：\(error.localizedDescription)"])))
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
        // Clear stale dimensions from previous camera/resolution before reconfiguring.
        sampleQueue.sync {
            latestVideoSize = nil
        }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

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
            let supportedPix = videoOutput.availableVideoPixelFormatTypes
            if supportedPix.contains(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
                videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ]
            } else if supportedPix.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
                videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                ]
            }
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
        let supportedCodecs = videoOutput.availableVideoCodecTypesForAssetWriter(writingTo: .mov)
        let effectiveCodecLabel: String = supportedCodecs.contains(currentCodec.avCodec)
            ? currentCodec.title
            : (supportedCodecs.contains(.hevc) ? "HEVC" : "H.264")
        DispatchQueue.main.async {
            self.activeFormatLabel = applied
            self.activeCodecLabel = effectiveCodecLabel
            self.zoomFactor = 1.0
            self.maxZoomFactor = maxZ
        }
    }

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
                    // Explicitly disable iOS 18+ auto low-light FPS drop before locking constant FPS.
                    if #available(iOS 18.0, *), chosen.isAutoVideoFrameRateSupported {
                        device.isAutoVideoFrameRateEnabled = false
                    }
                    let frameDur = CMTime(value: 1, timescale: CMTimeScale(tfps))
                    device.activeVideoMinFrameDuration = frameDur
                    device.activeVideoMaxFrameDuration = frameDur
                    activeAppliedFPS = tfps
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
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                if asbd.mSampleRate > 0 { latestAudioSampleRate = asbd.mSampleRate }
                if asbd.mChannelsPerFrame > 0 { latestAudioChannels = Int(asbd.mChannelsPerFrame) }
            }

            onAudioSampleBuffer?(sampleBuffer)

            if writingActive, writerSessionStarted, let w = writer, w.status == .writing,
               let aIn = audioWriterInput, aIn.isReadyForMoreMediaData {
                aIn.append(sampleBuffer)
            }
            return
        }

        if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) {
            latestVideoSize = (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
        }

        guard writingActive, let w = writer else { return }
        if w.status == .failed {
            let errMsg = w.error?.localizedDescription ?? "编码器异常中止"
            writingActive = false
            writer = nil
            videoWriterInput = nil
            audioWriterInput = nil
            if let url = activeOutputURL { try? FileManager.default.removeItem(at: url) }
            activeOutputURL = nil
            DispatchQueue.main.async {
                self.durationTimer?.invalidate()
                self.durationTimer = nil
                self.isRecording = false
                self.isSaving = false
                self.errorMessage = "录像中断：\(errMsg)"
            }
            return
        }
        guard w.status == .writing, let vIn = videoWriterInput else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return }
        if !writerSessionStarted {
            w.startSession(atSourceTime: pts)
            writerSessionStarted = true
            lastVideoPTS = pts
        } else if lastVideoPTS.isValid && CMTimeCompare(pts, lastVideoPTS) <= 0 {
            // Skip rare duplicate or non-monotonic frame timestamps during thermal/interruption jitter.
            return
        } else {
            lastVideoPTS = pts
        }
        if vIn.isReadyForMoreMediaData {
            vIn.append(sampleBuffer)
        }
    }
}

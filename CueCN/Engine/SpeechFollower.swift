import AVFoundation
import CoreMedia
import QuartzCore
import Speech

/// Listens to the microphone and streams live Chinese/English transcripts on-device.
///
/// Supports two audio sources:
/// 1. Standalone `AVAudioEngine` (for PiP floating over Apple's native Camera app).
/// 2. External `CMSampleBuffer` feed from `CameraRecorder` (for Built-In 4K Camera mode —
///    one unified microphone stream feeds both video recording and Voice Scroll with zero conflict).
final class SpeechFollower {

    enum Status: Equatable {
        case idle
        case listening
        case interrupted
        case unavailable(String)
    }

    var onHypothesis: (([String]) -> Void)?
    var onNewUtterance: (() -> Void)?
    var onLevel: ((Float) -> Void)?
    var onStatus: ((Status) -> Void)?

    private var language: SpeechLanguage = PrompterSettings.shared.language
    private var recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: PrompterSettings.shared.language.rawValue))
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private let audioQueue = DispatchQueue(label: "cuecn.audio.control", qos: .userInitiated)
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0

    private var running = false
    private var recognizing = false
    private var externalAudio = false
    private var recovering = false
    private var taskStarted = Date()
    private var lastResultAt = Date()
    private var lastTokenCount = 0
    private var lastLevelDispatch: CFTimeInterval = 0
    private var housekeeping: Timer?
    private var observers: [NSObjectProtocol] = []

    private var contextualStrings: [String] = []
    private var globalContext: [String] = []
    private weak var doc: ScriptDocument?
    private var contextWord = 0

    private var live: AnyObject?
    private var liveFailed = false
    private var languageModel: AnyObject?
    private var modelKey = ""
    private var restartWhenQuiet = false

    private(set) var status: Status = .idle {
        didSet { if status != oldValue { onStatus?(status) } }
    }

    // MARK: - Permissions

    static func requestPermissions() async -> Bool {
        let speech = await requestSpeechPermission()
        let mic = await AVAudioApplication.requestRecordPermission()
        return speech && mic
    }

    static func requestSpeechPermission() async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
    }

    // MARK: - Script context & language

    func setLanguage(_ newLanguage: SpeechLanguage) {
        guard newLanguage != language else { return }
        language = newLanguage
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: newLanguage.rawValue))
        liveFailed = false
        languageModel = nil
        modelKey = ""
        if running && recognizing {
            stopTask()
            startTask()
        }
    }

    func updateContext(near word: Int) {
        guard let doc, abs(word - contextWord) >= (doc.isChinese ? 24 : 15) else { return }
        contextWord = word
        contextualStrings = globalContext + doc.upcomingContext(from: word)
        #if compiler(>=6.2)
        lock.lock()
        let l = live
        lock.unlock()
        if #available(iOS 26, macOS 26, *), let l = l as? LiveTranscriber { l.setContext(contextualStrings) }
        #endif
    }

    func prepare(for doc: ScriptDocument, scriptText: String, language: SpeechLanguage) {
        self.doc = doc
        self.language = language
        self.recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue))
        self.liveFailed = false
        contextWord = 0
        globalContext = doc.distinctiveWords(limit: 36)
        contextualStrings = globalContext + doc.upcomingContext(from: 0)

        guard language == .english else {
            languageModel = nil
            modelKey = ""
            return
        }
        let sentences = doc.sentences(limit: 1200)
        guard !sentences.isEmpty else { return }
        var hasher = Hasher()
        hasher.combine(language.rawValue)
        hasher.combine(scriptText)
        let key = String(UInt(bitPattern: hasher.finalize()), radix: 36)
        guard key != modelKey else { return }
        modelKey = key
        languageModel = nil
        if #available(iOS 17, macOS 14, *) {
            let langId = language.rawValue
            Task { @MainActor [weak self] in
                let config = await Task.detached(priority: .utility) {
                    await SpeechFollower.buildLanguageModel(sentences: sentences, key: key, localeIdentifier: langId)
                }.value
                guard let self, self.modelKey == key, let config else { return }
                self.languageModel = config
                if self.recognizing { self.restartWhenQuiet = true }
            }
        }
    }

    @available(iOS 17, macOS 14, *)
    private static func buildLanguageModel(sentences: [String], key: String, localeIdentifier: String) async -> SFSpeechLanguageModel.Configuration? {
        let fm = FileManager.default
        let dir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("CueCNLM", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dataURL = dir.appendingPathComponent("\(key).bin")
        let lmURL = dir.appendingPathComponent("\(key).lm")
        let vocabURL = dir.appendingPathComponent("\(key).vocab")
        let config = SFSpeechLanguageModel.Configuration(languageModel: lmURL, vocabulary: vocabURL)
        if fm.fileExists(atPath: lmURL.path) { return config }

        if let old = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]),
           old.count > 12 {
            let sorted = old.sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a < b
            }
            for u in sorted.prefix(old.count - 8) { try? fm.removeItem(at: u) }
        }

        let data = SFCustomLanguageModelData(locale: Locale(identifier: localeIdentifier),
                                             identifier: (Bundle.main.bundleIdentifier ?? "cuecn") + ".script",
                                             version: key)
        for s in sentences {
            data.insert(phraseCount: SFCustomLanguageModelData.PhraseCount(phrase: s, count: 40))
        }
        do {
            try await data.export(to: dataURL)
            try await SFSpeechLanguageModel.prepareCustomLanguageModel(for: dataURL,
                                                                      clientIdentifier: Bundle.main.bundleIdentifier ?? "cuecn",
                                                                      configuration: config)
            return config
        } catch {
            return nil
        }
    }

    // MARK: - Running (Standalone vs External Camera Audio)

    func start(recognize: Bool) {
        externalAudio = false
        recognizing = recognize
        if running {
            if recognize && task == nil && live == nil { startTask() }
            if !recognize { stopTask() }
            return
        }
        running = true
        observeSystem()
        housekeeping = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tickHousekeeping()
        }
        audioQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.configureSession()
                self.startKeepAlive()
                try self.startEngine()
                DispatchQueue.main.async {
                    guard self.running else { return }
                    self.status = .listening
                    if self.recognizing { self.startTask() }
                }
            } catch {
                CueLog.write("mic start failed: \(error)")
                DispatchQueue.main.async {
                    guard self.running else { return }
                    self.status = .unavailable("麦克风不可用，可先使用匀速滚屏")
                }
            }
        }
    }

    /// Starts speech recognition fed externally by `CameraRecorder`'s unified `AVCaptureAudioDataOutput`.
    func startExternal(recognize: Bool) {
        externalAudio = true
        recognizing = recognize
        if running {
            if recognize && task == nil && live == nil { startTask() }
            if !recognize { stopTask() }
            return
        }
        running = true
        status = .listening
        if recognize { startTask() }
        housekeeping = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tickHousekeeping()
        }
    }

    /// Receives live microphone `CMSampleBuffer` directly from `CameraRecorder`.
    func feedExternalAudio(_ sampleBuffer: CMSampleBuffer) {
        guard running else { return }
        lock.lock()
        let req = request
        let liveRecognizer = live
        lock.unlock()

        #if compiler(>=6.2)
        if #available(iOS 26, macOS 26, *), let l = liveRecognizer as? LiveTranscriber {
            if let pcm = Self.makePCMBuffer(from: sampleBuffer) {
                l.append(pcm)
            }
        } else {
            req?.appendAudioSampleBuffer(sampleBuffer)
        }
        #else
        _ = liveRecognizer
        req?.appendAudioSampleBuffer(sampleBuffer)
        #endif

        guard req != nil || liveRecognizer != nil else { return }
        let now = CACurrentMediaTime()
        if now - lastLevelDispatch < 0.065 { return }
        lastLevelDispatch = now
        if let level = Self.computeLevel(from: sampleBuffer) {
            DispatchQueue.main.async { [weak self] in self?.onLevel?(level) }
        }
    }

    func setRecognizing(_ on: Bool) {
        guard on != recognizing else { return }
        recognizing = on
        if on { startTask() } else { stopTask() }
    }

    func stop() {
        let wasExternal = externalAudio
        running = false
        recognizing = false
        externalAudio = false
        housekeeping?.invalidate()
        housekeeping = nil
        stopTask()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        status = .idle
        guard !wasExternal else { return }
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
            self.keepAlive?.stop()
            self.keepAlive = nil
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
    }

    func restartTask() {
        guard running, recognizing else { return }
        #if compiler(>=6.2)
        if #available(iOS 26, macOS 26, *), let l = live as? LiveTranscriber {
            l.reset()
            return
        }
        #endif
        stopTask()
        startTask()
    }

    // MARK: - CMSampleBuffer helpers (for unified Camera audio feed)

    private static func makePCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0 else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: desc)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(numSamples)) else {
            return nil
        }
        pcm.frameLength = AVAudioFrameCount(numSamples)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(numSamples),
            into: pcm.mutableAudioBufferList
        )
        return status == noErr ? pcm : nil
    }

    private static func computeLevel(from sampleBuffer: CMSampleBuffer) -> Float? {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return nil }
        let asbd = asbdPtr.pointee
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var length = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              let rawPtr = dataPtr, length > 0 else { return nil }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        var rms: Float = 0
        if isFloat && asbd.mBitsPerChannel == 32 {
            let count = length / MemoryLayout<Float>.size
            guard count > 0 else { return nil }
            let samples = rawPtr.withMemoryRebound(to: Float.self, capacity: count) { $0 }
            var sum: Float = 0
            var n = 0
            for i in stride(from: 0, to: count, by: 4) {
                let v = samples[i]
                sum += v * v
                n += 1
            }
            rms = sqrt(sum / Float(max(1, n)))
        } else if asbd.mBitsPerChannel == 16 {
            let count = length / MemoryLayout<Int16>.size
            guard count > 0 else { return nil }
            let samples = rawPtr.withMemoryRebound(to: Int16.self, capacity: count) { $0 }
            var sum: Float = 0
            var n = 0
            for i in stride(from: 0, to: count, by: 4) {
                let v = Float(samples[i]) / 32768.0
                sum += v * v
                n += 1
            }
            rms = sqrt(sum / Float(max(1, n)))
        } else {
            return nil
        }
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 65) / 50))
    }

    // MARK: - Standalone AVAudioEngine (PiP mode)

    private func configureSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
        #endif
    }

    private var keepAlive: AVAudioPlayer?

    private func startKeepAlive() {
        if let p = keepAlive {
            if !p.isPlaying { p.play() }
            return
        }
        guard let p = try? AVAudioPlayer(data: Self.silence(seconds: 2)) else { return }
        p.numberOfLoops = -1
        p.prepareToPlay()
        p.play()
        keepAlive = p
    }

    private static func silence(seconds: Double) -> Data {
        let rate: UInt32 = 8000
        let samples = UInt32(Double(rate) * seconds)
        var d = Data()
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put32(36 + samples * 2)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); put32(16); put16(1); put16(1); put32(rate); put32(rate * 2); put16(2); put16(16)
        d.append(contentsOf: Array("data".utf8)); put32(samples * 2)
        d.append(Data(count: Int(samples * 2)))
        return d
    }

    private func startEngine() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "CueCN", code: 1)
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.consume(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    private func consume(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let req = request
        let liveRecognizer = live
        lock.unlock()

        #if compiler(>=6.2)
        if #available(iOS 26, macOS 26, *), let l = liveRecognizer as? LiveTranscriber {
            l.append(buffer)
        } else {
            req?.append(buffer)
        }
        #else
        _ = liveRecognizer
        req?.append(buffer)
        #endif

        guard req != nil || liveRecognizer != nil else { return }
        let now = CACurrentMediaTime()
        if now - lastLevelDispatch < 0.065 { return }
        lastLevelDispatch = now

        guard let ch = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }
        var sum: Float = 0
        for i in stride(from: 0, to: n, by: 4) { sum += ch[i] * ch[i] }
        let rms = sqrt(sum / Float((n + 3) / 4))
        let db = 20 * log10(max(rms, 1e-6))
        let level = min(1, max(0, (db + 65) / 50))
        DispatchQueue.main.async { [weak self] in self?.onLevel?(level) }
    }

    // MARK: - Recognition tasks

    private func startTask() {
        let auth = SFSpeechRecognizer.authorizationStatus()
        guard auth == .authorized else {
            if auth == .denied || auth == .restricted {
                status = .unavailable("请在「设置→灵动提词」开启语音识别权限")
            }
            return
        }
        #if compiler(>=6.2)
        if #available(iOS 26, macOS 26, *), !liveFailed {
            startLive()
            return
        }
        #endif
        startLegacyTask()
    }

    #if compiler(>=6.2)
    @available(iOS 26, macOS 26, *)
    private func startLive() {
        guard live == nil else { return }
        let l = LiveTranscriber()
        l.onTokens = { [weak self] tokens in
            guard let self, self.running, self.recognizing else { return }
            self.lastResultAt = Date()
            self.onHypothesis?(tokens)
        }
        l.onReset = { [weak self] in self?.onNewUtterance?() }
        l.onEnded = { [weak self, weak l] in
            guard let self, let l else { return }
            var matched = false
            self.lock.withLock {
                if self.live === l {
                    self.live = nil
                    matched = true
                }
            }
            guard matched, self.running, self.recognizing else { return }
            CueLog.write("LiveTranscriber stream ended unexpectedly — restarting")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.running, self.recognizing, self.live == nil, self.task == nil else { return }
                self.startTask()
            }
        }
        lock.lock()
        live = l
        lock.unlock()
        onNewUtterance?()
        if status != .listening { status = .listening }
        let words = contextualStrings
        let lang = language
        Task { @MainActor [weak self] in
            do {
                try await l.start(language: lang, contextualStrings: words, onDownloading: { [weak self] in
                    DispatchQueue.main.async {
                        self?.status = .unavailable("首次使用正在下载离线中文语音模型，请保持联网稍候…")
                    }
                })
                guard let self, self.running, self.recognizing else { return }
                self.status = .listening
            } catch {
                guard let self else { return }
                self.lock.withLock {
                    if self.live === l { self.live = nil }
                }
                l.stop()
                self.liveFailed = true
                if self.running && self.recognizing { self.startLegacyTask() }
            }
        }
    }
    #endif

    private func startLegacyTask() {
        guard let recognizer else {
            status = .unavailable("当前系统不支持该语言识别")
            return
        }
        guard recognizer.isAvailable else {
            status = .unavailable("语音识别暂不可用")
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.addsPunctuation = false

        let requireOnDevice = PrompterSettings.shared.onDeviceOnly
        if requireOnDevice {
            guard recognizer.supportsOnDeviceRecognition else {
                status = .unavailable("请在「设置→通用→键盘」启用听写以下载离线中文语音包")
                return
            }
            req.requiresOnDeviceRecognition = true
        } else {
            req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        }

        req.contextualStrings = contextualStrings
        if #available(iOS 17, macOS 14, *), let lm = languageModel as? SFSpeechLanguageModel.Configuration {
            req.customizedLanguageModel = lm
        }
        lock.lock()
        request = req
        lock.unlock()

        generation += 1
        let gen = generation
        taskStarted = Date()
        lastResultAt = Date()
        lastTokenCount = 0
        restartWhenQuiet = false
        onNewUtterance?()
        let useCN = (language == .chinese)
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            DispatchQueue.main.async {
                self?.handle(text: text, isFinal: isFinal, error: error, generation: gen, chineseNumbers: useCN)
            }
        }
        if status != .listening { status = .listening }
    }

    private func stopTask() {
        lock.lock()
        let req = request
        request = nil
        let liveRecognizer = live
        live = nil
        lock.unlock()
        #if compiler(>=6.2)
        if #available(iOS 26, macOS 26, *), let l = liveRecognizer as? LiveTranscriber { l.stop() }
        #else
        _ = liveRecognizer
        #endif
        req?.endAudio()
        task?.cancel()
        task = nil
        generation += 1
    }

    private func handle(text: String?, isFinal: Bool, error: Error?, generation gen: Int, chineseNumbers: Bool) {
        guard gen == generation, running, recognizing else { return }
        if let text {
            let tokens = TextNormalizer.tokens(text, chineseNumbers: chineseNumbers)
            if tokens.count != lastTokenCount { lastResultAt = Date() }
            lastTokenCount = tokens.count
            onHypothesis?(tokens)
        }
        if isFinal || error != nil {
            stopTask()
            DispatchQueue.main.asyncAfter(deadline: .now() + (error != nil && text == nil ? 0.45 : 0.08)) { [weak self] in
                guard let self, self.running, self.recognizing, self.task == nil && self.live == nil else { return }
                self.startTask()
            }
        }
    }

    private func tickHousekeeping() {
        guard running else { return }
        if !externalAudio {
            audioQueue.async { [weak self] in
                guard let self else { return }
                self.startKeepAlive()
                if !self.engine.isRunning {
                    let now = Date().timeIntervalSinceReferenceDate
                    if now - self.lastMicRetry > 1.5 {
                        self.lastMicRetry = now
                        self.recoverOnAudioQueue()
                    }
                }
            }
        }
        guard recognizing else { return }
        if live != nil { return }
        if task == nil && (externalAudio || engine.isRunning) { startTask(); return }
        let age = Date().timeIntervalSince(taskStarted)
        let quiet = Date().timeIntervalSince(lastResultAt)
        let tokenCap = language == .chinese ? 240 : 160
        if (quiet > 0.9 && (age > 45 || lastTokenCount > tokenCap || restartWhenQuiet)) || age > 110 {
            stopTask()
            startTask()
        }
    }

    private func observeSystem() {
        #if os(iOS)
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard let self, !self.externalAudio,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let reason = (note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt).map(String.init) ?? "-"
            CueLog.write("audio interruption \(type == .began ? "began" : "ended") reason \(reason) engine \(self.engine.isRunning)")
            if type == .began {
                self.status = .interrupted
            } else {
                self.scheduleRecover()
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            guard let self, !self.externalAudio else { return }
            self.scheduleRecover()
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            guard let self, !self.externalAudio else { return }
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).map(String.init) ?? "-"
            CueLog.write("route change reason \(reason) engine \(self.engine.isRunning)")
            guard self.running, !self.engine.isRunning else { return }
            self.scheduleRecover()
        })
        #endif
        observers.append(NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, !self.externalAudio else { return }
            CueLog.write("engine configuration change, running \(self.engine.isRunning)")
            self.scheduleRecover()
        })
    }

    private var lastMicRetry: Double = 0

    private func scheduleRecover() {
        guard running, !externalAudio else { return }
        audioQueue.async { [weak self] in
            self?.recoverOnAudioQueue()
        }
    }

    private func recoverOnAudioQueue() {
        guard !recovering, !externalAudio else { return }
        recovering = true
        defer { recovering = false }
        startKeepAlive()
        if engine.isRunning {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running else { return }
                if self.status != .listening { self.status = .listening }
            }
            return
        }
        do {
            try configureSession()
            try startEngine()
            CueLog.write("mic back")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running else { return }
                if self.recognizing { self.stopTask(); self.startTask() }
                self.status = .listening
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running else { return }
                if self.status != .interrupted { CueLog.write("mic still busy: \(error)") }
                self.status = .interrupted
            }
        }
    }
}

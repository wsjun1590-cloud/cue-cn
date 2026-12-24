import AVFoundation
import QuartzCore
import Speech

/// Listens to the microphone and streams live Chinese/English transcripts on-device.
///
/// Stability-hardened for iPhone Camera multitasking:
/// - Uses standard `installTap` (never allocates on CoreAudio's real-time render thread).
/// - Runs audio session recovery off the main thread on a serial queue so the UI never freezes.
/// - Skips unnecessary custom LM compilation for Chinese scripts to save RAM alongside 4K Camera.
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
        let speech = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        return speech && mic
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

        // Apple's SFCustomLanguageModelData compilation consumes heavy RAM/CPU and does not
        // improve zh-CN; skip it for Chinese to keep memory headroom clean for 4K Camera.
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
            Task.detached(priority: .utility) { [weak self] in
                let config = await Self.buildLanguageModel(sentences: sentences, key: key, localeIdentifier: langId)
                await MainActor.run {
                    guard let self, self.modelKey == key, let config else { return }
                    self.languageModel = config
                    if self.recognizing { self.restartWhenQuiet = true }
                }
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

    // MARK: - Running

    func start(recognize: Bool) {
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

    func setRecognizing(_ on: Bool) {
        guard on != recognizing else { return }
        recognizing = on
        if on { startTask() } else { stopTask() }
    }

    func stop() {
        running = false
        recognizing = false
        housekeeping?.invalidate()
        housekeeping = nil
        stopTask()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        status = .idle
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

    // MARK: Staying alive in background over Camera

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
        // Standard tap avoids allocating memory on CoreAudio's real-time render thread
        // while still delivering ~21 ms low-latency chunks at 48 kHz.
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

        // Throttle main-thread RMS meter updates to ~15 Hz to keep CPU & UI cool.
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

    private func startTask() {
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
        guard recognizing else { return }
        if live != nil { return }
        if task == nil && engine.isRunning { startTask(); return }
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
            guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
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
            self?.scheduleRecover()
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            guard let self else { return }
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).map(String.init) ?? "-"
            CueLog.write("route change reason \(reason) engine \(self.engine.isRunning)")
            guard self.running, !self.engine.isRunning else { return }
            self.scheduleRecover()
        })
        #endif
        observers.append(NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            CueLog.write("engine configuration change, running \(self?.engine.isRunning ?? false)")
            self?.scheduleRecover()
        })
    }

    private var lastMicRetry: Double = 0

    private func scheduleRecover() {
        guard running else { return }
        audioQueue.async { [weak self] in
            self?.recoverOnAudioQueue()
        }
    }

    private func recoverOnAudioQueue() {
        guard !recovering else { return }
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

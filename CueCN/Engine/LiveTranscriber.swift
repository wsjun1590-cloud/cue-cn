import AVFoundation
import CoreMedia
import Speech

#if compiler(>=6.2)
/// Low-latency live transcription with Apple's SpeechAnalyzer (iOS 26+).
///
/// Volatile results arrive within a fraction of a second and are refined in place; finalized
/// text accumulates. The hypothesis handed out is finalized + current volatile text.
@available(iOS 26, macOS 26, *)
final class LiveTranscriber {

    /// Full hypothesis since the last reset. Main thread.
    var onTokens: (([String]) -> Void)?
    /// Hypothesis restarted from zero. Main thread.
    var onReset: (() -> Void)?
    /// Fired on MainActor if the underlying SpeechAnalyzer stream exits unexpectedly (e.g. after a phone call).
    var onEnded: (() -> Void)?

    private var language: SpeechLanguage = .chinese
    private var transcriber: SpeechTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var resultsTask: Task<Void, Never>?
    private var stoppedManually = false

    private let lock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?

    private var finalized: [String] = []
    private var volatile: [String] = []
    private var latestEnd: CMTime = .zero
    private var ignoreBefore: CMTime = .zero

    /// Sets up the on-device model (downloading it once if needed) and starts listening for audio.
    func start(language: SpeechLanguage, contextualStrings: [String], onDownloading: (() -> Void)? = nil) async throws {
        self.language = language
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language.rawValue)) else {
            throw NSError(domain: "CueCN", code: 2, userInfo: [NSLocalizedDescriptionKey: "当前语言暂不支持 SpeechAnalyzer"])
        }
        let t = SpeechTranscriber(locale: locale,
                                  transcriptionOptions: [],
                                  reportingOptions: [.volatileResults, .fastResults],
                                  attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
            onDownloading?()
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) else {
            throw NSError(domain: "CueCN", code: 3)
        }
        let (stream, cont) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let a = SpeechAnalyzer(modules: [t], options: .init(priority: .userInitiated, modelRetention: .processLifetime))

        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try? await a.setContext(context)
        }

        transcriber = t
        analyzer = a
        stoppedManually = false
        lock.withLock {
            continuation = cont
            analyzerFormat = format
            converter = nil
        }

        resultsTask = Task { @MainActor [weak self] in
            do {
                for try await result in t.results {
                    self?.handle(text: String(result.text.characters), range: result.range, isFinal: result.isFinal)
                }
            } catch {}
            guard let self, !self.stoppedManually else { return }
            self.onEnded?()
        }
        try await a.start(inputSequence: stream)
    }

    func setContext(_ strings: [String]) {
        guard let a = analyzer else { return }
        let context = AnalysisContext()
        context.contextualStrings[.general] = strings
        Task { try? await a.setContext(context) }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let cont = continuation
        let format = analyzerFormat
        guard let cont, let format else {
            lock.unlock()
            return
        }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        let conv = converter
        lock.unlock()
        guard let conv else { return }

        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 128)
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = conv.convert(to: out, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        if error == nil, status != .error, out.frameLength > 0 {
            cont.yield(AnalyzerInput(buffer: out))
        }
    }

    func reset() {
        ignoreBefore = latestEnd
        finalized = []
        volatile = []
        onReset?()
    }

    func stop() {
        stoppedManually = true
        lock.lock()
        continuation?.finish()
        continuation = nil
        analyzerFormat = nil
        converter = nil
        lock.unlock()
        resultsTask?.cancel()
        resultsTask = nil
        let a = analyzer
        analyzer = nil
        transcriber = nil
        Task { await a?.cancelAndFinishNow() }
    }

    private func handle(text: String, range: CMTimeRange, isFinal: Bool) {
        if CMTimeCompare(range.end, latestEnd) > 0 { latestEnd = range.end }
        if CMTimeCompare(range.start, ignoreBefore) < 0 { return }
        let tokens = TextNormalizer.tokens(text, chineseNumbers: language == .chinese)
        if isFinal {
            finalized.append(contentsOf: tokens)
            volatile = []
        } else {
            volatile = tokens
        }
        onTokens?(finalized + volatile)
        let cap = language == .chinese ? 240 : 160
        if isFinal && finalized.count > cap {
            finalized = []
            volatile = []
            onReset?()
        }
    }
}
#endif

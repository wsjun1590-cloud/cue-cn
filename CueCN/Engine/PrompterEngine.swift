import CoreGraphics
import CoreMedia
import Foundation
import Observation
import QuartzCore
import UIKit

/// Runs one prompting session: listens, follows, scrolls, and feeds both the in-app preview
/// and the floating Picture-in-Picture window from the same frames.
@Observable
final class PrompterEngine {

    var title: String
    private(set) var canvasAspect: Double = 2.2
    let points: [String]
    var mode: FollowMode { didSet { if mode != oldValue { modeChanged() } } }
    var pointsLayout: PointsLayout { didSet { if pointsLayout != oldValue { geometryChanged() } } }
    private(set) var isPaused = false
    private(set) var isFloating = false
    private(set) var canFloat = false
    private(set) var hearing = false
    private(set) var isAdLibbing = false
    private(set) var problem: String?
    private(set) var progressPercent = 0
    private(set) var currentPoint = 0

    @ObservationIgnored let settings = PrompterSettings.shared
    @ObservationIgnored let doc: ScriptDocument
    @ObservationIgnored let spoken: SpokenMarks
    @ObservationIgnored let pip = PiPController()
    @ObservationIgnored var onRedraw: (() -> Void)?
    /// When set (e.g. in Built-In 4K Camera Mode), overrides the nominal canvas dimensions so the
    /// freely resizable overlay wraps text crisply to its exact pixel size.
    @ObservationIgnored var customCanvasSize: CGSize?
    /// Background opacity for the prompter canvas (1.0 for PiP/standalone, translucent in Camera mode).
    @ObservationIgnored var backgroundAlpha: CGFloat = 1.0

    @ObservationIgnored private let aligner: SpeechAligner
    @ObservationIgnored private let pointTracker: PointTracker
    @ObservationIgnored private let follower = SpeechFollower()
    @ObservationIgnored private let tilt = TiltController()
    @ObservationIgnored private let encoder = FrameEncoder()
    @ObservationIgnored private var timer: DispatchSourceTimer?
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var scrollVelocity: CGFloat = 0

    @ObservationIgnored private(set) var position: Double = 0
    @ObservationIgnored private var scrollY: CGFloat = 0
    @ObservationIgnored private var pointsScroll: CGFloat = 0
    @ObservationIgnored private var layout: PrompterLayout?
    @ObservationIgnored private var pointsLayoutCache: PointsTextLayout?
    @ObservationIgnored private var geometryKey = ""
    @ObservationIgnored private var level: Float = 0
    @ObservationIgnored private var listening = false
    @ObservationIgnored private var hypCount = 0
    @ObservationIgnored private var commandBase = 0
    @ObservationIgnored private var pending: (match: VoiceCommands.Match, at: CFTimeInterval)?
    @ObservationIgnored private var toast: (text: String, at: CFTimeInterval)?
    @ObservationIgnored private var dirty = true
    @ObservationIgnored private var lastTick = CACurrentMediaTime()
    @ObservationIgnored private var lastPiPFrame: CFTimeInterval = 0
    @ObservationIgnored private var lastHeard: CFTimeInterval = 0
    @ObservationIgnored private var lastVoice: CFTimeInterval = 0
    @ObservationIgnored private var lastAdvanceAt: CFTimeInterval = 0
    @ObservationIgnored private var hypCount0 = 0
    @ObservationIgnored private var leadPosition: Double = 0
    @ObservationIgnored private var leadBase: Double = 0
    @ObservationIgnored private var advances: [(t: CFTimeInterval, w: Double)] = []
    @ObservationIgnored private var pipPixelWidth = 1200
    @ObservationIgnored private var dragging = false
    @ObservationIgnored private var tiltWasMoving = false
    @ObservationIgnored private var lastTiltStep: CFTimeInterval = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var activeLanguage: SpeechLanguage
    @ObservationIgnored private var pendingAutoOpenCamera = false
    @ObservationIgnored private var appInBackground = false
    @ObservationIgnored private var bgObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastWindowSize: CGSize = .zero

    init(script: Script) {
        title = script.displayTitle
        points = script.pointList
        doc = ScriptDocument(text: script.body)
        spoken = SpokenMarks(count: doc.words.count)
        aligner = SpeechAligner(doc: doc)
        pointTracker = PointTracker(points: script.pointList)
        mode = PrompterSettings.shared.mode
        pointsLayout = script.pointList.isEmpty ? .off : script.pointsLayout
        activeLanguage = PrompterSettings.shared.language
        #if DEBUG
        if CommandLine.arguments.contains("-pinned"), !script.pointList.isEmpty { pointsLayout = .pinned }
        #endif
        follower.prepare(for: doc, scriptText: script.body, language: activeLanguage)
        wire()
    }

    private func wire() {
        follower.onHypothesis = { [weak self] in self?.handle(hypothesis: $0) }
        follower.onNewUtterance = { [weak self] in
            guard let self else { return }
            self.hypCount = 0
            self.hypCount0 = 0
            self.commandBase = 0
            self.pending = nil
            self.aligner.newUtterance()
            self.pointTracker.newUtterance()
        }
        follower.onLevel = { [weak self] l in
            guard let self else { return }
            self.level = l > self.level ? self.level * 0.3 + l * 0.7 : self.level * 0.85 + l * 0.15
            // Tripod filming is often 1–1.5m away, so use sensitive voice-activity thresholds.
            if l > 0.18 { self.lastHeard = CACurrentMediaTime() }
            if l > 0.08 { self.lastVoice = CACurrentMediaTime() }
        }
        follower.onStatus = { [weak self] status in
            guard let self else { return }
            switch status {
            case .listening:
                self.listening = true
                self.problem = nil
            case .idle:
                self.listening = false
            case .interrupted:
                self.listening = false
                self.problem = "麦克风被占用，正在自动重连…"
            case .unavailable(let why):
                self.listening = false
                self.problem = why
            }
            self.dirty = true
        }

        pip.isPaused = { [weak self] in self?.isPaused ?? false }
        pip.overlay.content = { [weak self] in (self?.currentFrame, self?.drawnTurn ?? 0) }
        pip.onSetPlaying = { [weak self] playing in self?.setPaused(!playing) }
        pip.onActiveChanged = { [weak self] active in
            guard let self else { return }
            self.isFloating = active
            self.dirty = true
            if active && self.pendingAutoOpenCamera {
                self.pendingAutoOpenCamera = false
                self.openCameraViaShortcutAfterDelay()
            }
        }
        pip.onPossibleChanged = { [weak self] possible in self?.canFloat = possible }
        pip.onRenderSize = { [weak self] size in
            guard let self else { return }
            let screenAspect = self.settings.shape == .landscape ? 1 / self.settings.shape.aspect : self.settings.shape.aspect
            let w = max(Int(size.width), Int(Double(size.height) * screenAspect))
            self.pipPixelWidth = min(1400, max(640, w))
            self.dirty = true
        }
    }

    // MARK: - Lifecycle

    func start(externalAudio: Bool = false) {
        guard !started else { return }
        started = true
        if !externalAudio {
            pip.setUp()
        }
        UIApplication.shared.isIdleTimerDisabled = true
        updateTilt()

        let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.fire))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link

        let nc = NotificationCenter.default
        bgObservers = [
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.appInBackground = true
                self?.displayLink?.isPaused = true
            },
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.appInBackground = false
                self?.displayLink?.isPaused = false
                self?.dirty = true
            },
        ]

        // Background 30 fps fallback timer used only while floating in PiP over Camera.
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(4))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if self.appInBackground && self.pip.isActive {
                self.tick()
            } else if CACurrentMediaTime() - self.lastTick > 0.05 {
                self.tick()
            }
        }
        t.resume()
        timer = t
        lastTick = CACurrentMediaTime()

        Task { @MainActor in
            let ok: Bool
            if externalAudio {
                ok = await SpeechFollower.requestSpeechPermission()
            } else {
                ok = await SpeechFollower.requestPermissions()
            }
            guard self.started else { return }
            if !ok {
                self.problem = "请允许麦克风与语音识别权限以开启语音跟读"
                if self.mode == .voice { self.mode = .auto }
            }
            if externalAudio {
                self.follower.startExternal(recognize: ok && self.mode == .voice)
            } else {
                self.follower.start(recognize: ok && self.mode == .voice)
            }
        }
    }

    func feedExternalAudio(_ sampleBuffer: CMSampleBuffer) {
        follower.feedExternalAudio(sampleBuffer)
    }

    func stop() {
        guard started else { return }
        started = false
        pendingAutoOpenCamera = false
        bgObservers.forEach(NotificationCenter.default.removeObserver)
        bgObservers = []
        timer?.cancel()
        timer = nil
        displayLink?.invalidate()
        displayLink = nil
        follower.stop()
        tilt.stop()
        pip.tearDown()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: - Controls

    func float() {
        if isFloating {
            pendingAutoOpenCamera = false
            pip.stop()
        } else {
            let shortcutName = settings.cameraShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingAutoOpenCamera = settings.autoOpenCameraOnFloat && !shortcutName.isEmpty
            pip.start()
        }
    }

    func refreshNow() {
        geometryKey = ""
        dirty = true
        DispatchQueue.main.async { [weak self] in
            self?.tick()
        }
    }

    private func openCameraViaShortcutAfterDelay() {
        let name = settings.cameraShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "shortcuts://run-shortcut?name=\(encoded)") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    func togglePause() { setPaused(!isPaused) }

    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        if !paused {
            aligner.move(toToken: doc.tokenIndex(forWord: Int(position)), hypothesisCount: hypCount)
            isAdLibbing = false
            tilt.recenter()
        }
        pip.refreshControls()
        dirty = true
    }

    func restart() { jump(toWord: 0, toast: "回到顶部") }

    func backSentence() { run(.backSentence) }

    func nextSentence() { run(.nextSentence) }

    func recenterTilt() {
        tilt.recenter()
        showToast("已校准水平")
    }

    func nextPoint() { run(.nextPoint) }
    func previousPoint() { run(.previousPoint) }

    func drag(by dy: CGFloat) {
        guard let layout else { return }
        dragging = true
        if pointsLayout == .only {
            pointsScroll = max(0, pointsScroll - dy)
        } else {
            scrollY -= dy
            let g = geometry()
            position = min(Double(doc.words.count), max(0, layout.position(forY: scrollY + (g.readingLineY - g.scriptTop) + layout.lineHeight * Self.readingBand / 2)))
        }
        dirty = true
    }

    func endDrag() {
        dragging = false
        aligner.move(toToken: doc.tokenIndex(forWord: Int(position)), hypothesisCount: hypCount)
        isAdLibbing = false
        dirty = true
    }

    // MARK: - Voice

    private func handle(hypothesis hyp: [String]) {
        hypCount = hyp.count

        let now = CACurrentMediaTime()
        // Only suppress a solitary stray filler/particle hallucination in dead room silence;
        // never drop real content speech spoken softly from tripod distance.
        if level < 0.05 && now - lastVoice > 4.0 && (hyp.count - hypCount0) == 1,
           let lastTok = hyp.last,
           TextNormalizer.fillers.contains(lastTok) || TextNormalizer.stopwords.contains(lastTok) {
            hypCount0 = hyp.count
            commandBase = hyp.count
            pending = nil
            return
        }
        hypCount0 = hyp.count

        if settings.voiceCommands, let m = VoiceCommands.find(in: hyp, from: commandBase) {
            if VoiceCommands.phrase(m.phrase, appearsIn: doc, near: aligner.position) {
                commandBase = m.end
                pending = nil
            } else if m.mightGrow {
                if pending?.match.end != m.end || pending?.match.command != m.command {
                    pending = (m, CACurrentMediaTime())
                }
                return
            } else {
                execute(m)
                return
            }
        } else {
            pending = nil
        }

        guard !isPaused, mode == .voice else { return }
        if pointsLayout != .off, pointTracker.update(hypothesis: hyp) {
            currentPoint = pointTracker.current
            dirty = true
        }
        if pointsLayout != .only {
            let moved = aligner.update(hypothesis: hyp)
            if isAdLibbing != aligner.isAdLibbing {
                isAdLibbing = aligner.isAdLibbing
                dirty = true
            }
            if moved {
                let old = position
                position = Double(aligner.wordPosition)
                lastAdvanceAt = now
                follower.updateContext(near: Int(position))
                let maxStep: Double = doc.isChinese ? 8 : 4
                if position > old && position - old <= maxStep {
                    advances.append((now, position))
                } else {
                    advances.removeAll()
                }
                advances.removeAll { now - $0.t > 5 }
                spoken.clear(from: Int(position))
                for t in aligner.heardTokens { spoken.mark(doc.wordIndex(forToken: t), now: now) }
                dirty = true
            }
        }
    }

    private func execute(_ m: VoiceCommands.Match) {
        pending = nil
        commandBase = m.end
        run(m.command)
        follower.restartTask()
    }

    private func run(_ command: VoiceCommand) {
        let w = min(Int(position), max(0, doc.words.count - 1))
        switch command {
        case .top:
            jump(toWord: 0, toast: command.label)
        case .backLines(let n):
            jump(toWord: lineStart(offset: -n), toast: command.label)
        case .skipLines(let n):
            jump(toWord: lineStart(offset: n), toast: command.label)
        case .backSentence:
            let s = doc.sentenceStart(containing: w)
            jump(toWord: w - s <= 2 ? doc.previousSentenceStart(before: s) : s, toast: command.label)
        case .nextSentence:
            jump(toWord: doc.nextSentenceStart(after: w), toast: command.label)
        case .skipParagraph:
            jump(toWord: doc.nextParagraphStart(after: w), toast: command.label)
        case .nextPoint, .previousPoint:
            guard !points.isEmpty else { return }
            let next = pointTracker.current + (command == .nextPoint ? 1 : -1)
            pointTracker.set(next, hypothesisCount: hypCount)
            currentPoint = pointTracker.current
            showToast(command.label)
        case .pause:
            setPaused(true)
            showToast(command.label)
        case .resume:
            setPaused(false)
            showToast(command.label)
        }
    }

    private func jump(toWord w: Int, toast label: String?) {
        let clamped = min(max(0, w), doc.words.count)
        position = Double(clamped)
        leadBase = position
        leadPosition = position
        scrollVelocity = 0
        advances.removeAll()
        if clamped == 0 {
            spoken.clear(from: 0)
        }
        aligner.move(toToken: doc.tokenIndex(forWord: clamped), hypothesisCount: hypCount)
        isAdLibbing = false
        follower.updateContext(near: clamped)
        if let label { showToast(label) }
        dirty = true
    }

    private func lineStart(offset: Int) -> Int {
        guard let layout, !layout.lines.isEmpty else { return Int(position) }
        let li = layout.lineIndex(forWord: Int(position))
        let target = min(max(0, li + offset), layout.lines.count - 1)
        return layout.lines[target].first
    }

    private func showToast(_ text: String) {
        toast = (text, CACurrentMediaTime())
        dirty = true
    }

    // MARK: - Modes

    private func modeChanged() {
        settings.mode = mode
        follower.setRecognizing(mode == .voice)
        aligner.move(toToken: doc.tokenIndex(forWord: Int(position)), hypothesisCount: hypCount)
        isAdLibbing = false
        updateTilt()
        dirty = true
    }

    private func updateTilt() {
        let wanted = mode == .tilt || (mode == .voice && settings.tiltInVoice)
        tiltWanted = wanted
        motionForSide = settings.shape == .landscape
        if wanted || motionForSide { tilt.start() } else { tilt.stop() }
    }

    private func geometryChanged() {
        geometryKey = ""
        dirty = true
    }

    // MARK: - Frame loop

    private struct Geometry {
        var size: CGSize
        var scriptSize: CGSize
        var pinnedRect: CGRect
        var padX: CGFloat
        var scriptTop: CGFloat
        var readingLineY: CGFloat
        var pinnedFont: CGFloat
    }

    private var pinnedFont: CGFloat { max(13, CGFloat(settings.fontSize) * 0.55) }

    private var pinnedStripHeight: CGFloat? {
        guard pointsLayout == .pinned, !points.isEmpty else { return nil }
        return PrompterRenderer.pinnedHeight(count: points.count, fontSize: pinnedFont)
    }

    private var nominalCanvasSize: CGSize {
        let w = settings.shape.canvasWidth
        return CGSize(width: w, height: (w / CGFloat(settings.shape.aspect)).rounded())
    }

    private var nominalWindowSize: CGSize {
        let c = nominalCanvasSize
        return settings.shape == .landscape ? CGSize(width: c.height, height: c.width) : c
    }

    private func geometry() -> Geometry {
        var size = customCanvasSize ?? nominalCanvasSize
        let win = pip.overlay.bounds.size
        if customCanvasSize == nil, pip.isActive, win.width >= 120, win.height >= 80 {
            let turned = settings.shape == .landscape
            size = CGSize(width: (turned ? win.height : win.width).rounded(),
                          height: (turned ? win.width : win.height).rounded())
        }
        size.width = max(120, size.width.rounded())
        size.height = max(80, size.height.rounded())
        var scriptSize = size
        var pinnedRect = CGRect.zero
        if let strip = pinnedStripHeight {
            let h = min(strip, size.height * 0.35)
            scriptSize.height = size.height - h
            pinnedRect = CGRect(x: 0, y: scriptSize.height, width: size.width, height: h)
        }
        let H = scriptSize.height
        let lineH = layout?.lineHeight ?? CGFloat(settings.fontSize) * 1.45
        let readingY = 6 + lineH * 0.15 + H * CGFloat(settings.readingLine)
        let padX = min(CGFloat(settings.margin), max(10, scriptSize.width * 0.035))
        let safeReadingY = max(4, min(readingY, max(4, H - lineH * 1.05)))
        return Geometry(size: size, scriptSize: scriptSize, pinnedRect: pinnedRect, padX: padX, scriptTop: 0,
                        readingLineY: safeReadingY, pinnedFont: pinnedFont)
    }

    private func ensureLayout(_ g: Geometry) {
        let width = g.scriptSize.width - g.padX * 2
        let key = "\(settings.fontSize)|\(width)|\(settings.margin)|\(settings.lineSpacing)|\(settings.readingLine)|\(settings.dimSpoken)|\(pointsLayout.rawValue)|\(settings.shape.rawValue)"
        guard key != geometryKey else { return }
        geometryKey = key
        layout = PrompterLayout(doc: doc, fontSize: CGFloat(settings.fontSize), width: width,
                                lineSpacing: CGFloat(settings.lineSpacing))
        pointsLayoutCache = points.isEmpty ? nil
            : PointsTextLayout(points: points, fontSize: CGFloat(settings.fontSize) * 0.85, width: width - CGFloat(settings.fontSize))
        if let layout {
            scrollY = scrollTarget(layout, geometry())
            scrollVelocity = 0
        }
        dirty = true
    }

    static let readingBand: CGFloat = 0

    private func scrollTarget(_ layout: PrompterLayout, _ g: Geometry) -> CGFloat {
        let contentY: CGFloat
        if layout.lines.isEmpty {
            contentY = 0
        } else if mode == .voice && !tiltWasMoving {
            let w = Int(leadPosition)
            contentY = w >= doc.words.count ? layout.contentHeight : layout.lines[layout.lineIndex(forWord: w)].y
        } else {
            contentY = layout.y(forPosition: position)
        }
        return contentY - layout.lineHeight * Self.readingBand / 2 - (g.readingLineY - g.scriptTop)
    }

    /// Conservative latency compensation in Voice mode ("说完才翻，不说绝对不动"):
    /// - Only nudges slightly ahead while the aligner is actively matching script words (`lastAdvanceAt`).
    /// - Never crosses onto the next line prematurely unless the current line is essentially finished;
    ///   when you pause speaking, `leadPosition` snaps back to `position` so the text never creeps.
    private func updateLead(now: CFTimeInterval, dt: Double) {
        let p = position
        if p < leadBase || mode != .voice || isPaused || dragging || tiltWasMoving {
            leadBase = p
            leadPosition = p
            return
        }
        leadBase = p
        let activelyMatching = (now - lastAdvanceAt) < 0.45 && (now - lastHeard) < 0.4
        guard activelyMatching else {
            leadPosition = p
            return
        }
        var rate: Double = doc.isChinese ? 5.2 : 2.5
        if let a = advances.first, let b = advances.last, b.t - a.t >= 1 {
            let raw = (b.w - a.w) / (b.t - a.t)
            rate = doc.isChinese ? min(8.5, max(2.5, raw)) : min(4.5, max(1.2, raw))
        }
        let maxLead: Double = doc.isChinese ? 1.1 : min(1.0, max(0.5, rate * 0.35))
        leadPosition += rate * dt
        var capped = min(max(leadPosition, p), p + maxLead, Double(doc.words.count))
        // Do not flip to the next visual line until the speaker has actually reached the last word
        // of the current line (or crossed into the next line).
        if let layout, !layout.lines.isEmpty {
            let curWord = max(0, min(doc.words.count - 1, Int(p)))
            let curLineIdx = layout.lineIndex(forWord: curWord)
            let lineEnd = layout.lines[curLineIdx].end
            if curWord < lineEnd - 1 {
                capped = min(capped, Double(lineEnd - 1))
            }
        }
        leadPosition = capped
    }

    func tickFromDisplay() { tick() }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = min(0.1, now - lastTick)
        lastTick = now

        if settings.language != activeLanguage {
            activeLanguage = settings.language
            follower.setLanguage(activeLanguage)
        }

        let g = geometry()
        ensureLayout(g)
        guard let layout else { return }
        let total = Double(doc.words.count)

        tilt.sensitivity = settings.tiltSensitivity
        tilt.reversed = settings.tiltReversed
        tilt.deadZone = mode == .tilt ? 5 : 10
        tilt.levelFollow = mode == .tilt ? 0.03 : 0.25
        if settings.mode != mode { mode = settings.mode }
        let tiltOn = mode == .tilt || (mode == .voice && settings.tiltInVoice)
        if tiltOn != tiltWanted || (settings.shape == .landscape) != motionForSide { updateTilt() }
        let turn = settings.shape == .landscape ? tilt.side : 0
        if turn != drawnTurn { drawnTurn = turn; dirty = true }
        if pip.isActive && now - lastPiPFrame > 0.5 { dirty = true }

        if !isPaused && !dragging {
            if pointsLayout == .only {
                if tiltOn, abs(tilt.velocity) > 0.45, now - lastTiltStep > 0.9 {
                    lastTiltStep = now
                    run(tilt.velocity > 0 ? .nextPoint : .previousPoint)
                }
            } else {
                switch mode {
                case .auto:
                    let unitsPerMin = doc.isChinese ? settings.autoSpeed : (settings.autoSpeed * 0.45)
                    position += unitsPerMin / 60 * dt
                case .tilt, .voice:
                    if tiltOn && tilt.isActive {
                        let scale: Double = doc.isChinese ? 12 : 7
                        position += tilt.velocity * scale * dt
                        tiltWasMoving = true
                        dirty = true
                    }
                }
                if tiltWasMoving && !tilt.isActive {
                    tiltWasMoving = false
                    aligner.move(toToken: doc.tokenIndex(forWord: Int(position)), hypothesisCount: hypCount)
                    isAdLibbing = false
                }
            }
            position = min(total, max(0, position))
        }

        updateLead(now: now, dt: dt)

        let readWord = Int(position)
        spoken.clear(from: readWord)
        spoken.fill(upTo: readWord, now: now)
        if spoken.isFading(now: now) { dirty = true }

        if let p = pending, now - p.at > 0.7 { execute(p.match) }

        let k = 1 - exp(-dt * 9)
        let oldScroll = scrollY
        if !dragging {
            let target = scrollTarget(layout, g)
            let lag = abs(target - scrollY) / max(1, layout.lineHeight)
            let omega: CGFloat = mode == .voice ? 9 + min(9, max(0, lag - 1) * 5) : 14
            var remaining = CGFloat(dt)
            while remaining > 0 {
                let h = min(remaining, 1.0 / 240.0)
                let accel = omega * omega * (target - scrollY) - 2 * omega * scrollVelocity
                scrollVelocity += accel * h
                scrollY += scrollVelocity * h
                remaining -= h
            }
            if abs(target - scrollY) < 0.05 && abs(scrollVelocity) < 0.5 {
                scrollY = target
                scrollVelocity = 0
            }
        } else {
            scrollVelocity = 0
        }
        if pointsLayout == .only, let pl = pointsLayoutCache, pl.items.indices.contains(currentPoint), !dragging {
            let target = max(0, pl.items[currentPoint].y - (g.size.height * 0.22))
            let old = pointsScroll
            pointsScroll += (target - pointsScroll) * CGFloat(k)
            if abs(pointsScroll - old) > 0.01 { dirty = true }
        }
        if abs(scrollY - oldScroll) > 0.01 { dirty = true }
        if toast != nil { dirty = true }

        let voiceOn: Float = now - lastVoice < 0.35 ? 1 : 0
        glow += (voiceOn - glow) * Float(1 - exp(-dt * (voiceOn > glow ? 12 : 4)))
        if listening && abs(glow - drawnLevel) > 0.03 { dirty = true }
        if let t = toast, now - t.at > 1.8 { toast = nil }

        let pct = total > 0 ? Int((position / total * 100).rounded()) : 0
        if pct != progressPercent { progressPercent = pct }
        let isHearing = listening && now - lastHeard < 0.6
        if isHearing != hearing { hearing = isHearing }

        guard dirty else { return }
        dirty = false
        drawnLevel = glow
        let frame = makeFrame(g, layout, now: now)
        currentFrame = frame
        if !appInBackground { onRedraw?() }
        let winSize = nominalWindowSize
        if winSize != lastWindowSize {
            lastWindowSize = winSize
            pip.setWindowSize(winSize)
        }
        let aspect = Double(nominalCanvasSize.width / nominalCanvasSize.height)
        if abs(aspect - canvasAspect) > 0.001 { canvasAspect = aspect }
        if pip.overlayInstalled { pip.overlay.setNeedsDisplay() }

        guard pip.usesFrames else { lastPiPFrame = now; return }
        if now - lastPiPFrame >= 1.0 / 62.0 {
            lastPiPFrame = now
            let pxW = pipPixelWidth
            let screen = turn == 0 ? g.size : CGSize(width: g.size.height, height: g.size.width)
            let pxH = Int((Double(pxW) * Double(screen.height) / Double(screen.width)).rounded())
            if let sample = encoder.makeSampleBuffer(pixelWidth: pxW, pixelHeight: pxH, logicalSize: g.size,
                                                     quarterTurn: turn,
                                                     draw: { PrompterRenderer.draw(frame, in: $0) }) {
                pip.enqueue(sample)
            }
        } else {
            dirty = true
        }
    }

    @ObservationIgnored private var tiltWanted = false
    @ObservationIgnored private var motionForSide = false
    @ObservationIgnored private var drawnTurn = 0
    @ObservationIgnored private var drawnLevel: Float = 0
    @ObservationIgnored private var glow: Float = 0
    @ObservationIgnored private(set) var currentFrame: PrompterFrame?

    private func makeFrame(_ g: Geometry, _ layout: PrompterLayout, now: CFTimeInterval) -> PrompterFrame {
        let indicator: PrompterFrame.Indicator
        if problem != nil && mode == .voice {
            indicator = .problem
        } else if isPaused {
            indicator = .paused
        } else {
            switch mode {
            case .voice:
                if !listening {
                    indicator = .problem
                } else if isAdLibbing {
                    indicator = .adLib
                } else {
                    indicator = .listening(glow)
                }
            case .tilt: indicator = .tilt
            case .auto: indicator = .auto
            }
        }
        var toastText: String? = nil
        var toastAlpha: CGFloat = 0
        if let t = toast {
            let age = now - t.at
            toastText = t.text
            toastAlpha = CGFloat(age < 1.3 ? 1 : max(0, 1 - (age - 1.3) / 0.5))
        }
        let total = Double(max(1, doc.words.count))
        return PrompterFrame(
            size: g.size,
            scriptSize: g.scriptSize,
            pinnedRect: g.pinnedRect,
            backgroundAlpha: backgroundAlpha,
            doc: doc,
            layout: layout,
            padX: g.padX,
            scriptTop: g.scriptTop,
            scrollY: scrollY,
            spoken: spoken,
            now: now,
            dimSpoken: settings.dimSpoken,
            readingLineY: g.readingLineY,
            pointsLayout: pointsLayout == .only ? pointsLayoutCache : nil,
            pointsScroll: pointsScroll,
            pinnedPoints: pointsLayout == .pinned ? points : [],
            pinnedFontSize: g.pinnedFont,
            currentPoint: currentPoint,
            indicator: indicator,
            showCornerIndicator: customCanvasSize == nil,
            progress: pointsLayout == .only ? 0 : position / total,
            toast: toastText,
            toastAlpha: toastAlpha
        )
    }
}

private final class DisplayLinkProxy: NSObject {
    weak var engine: PrompterEngine?
    init(_ engine: PrompterEngine) { self.engine = engine }
    @objc func fire() { engine?.displayTick() }
}

extension PrompterEngine {
    fileprivate func displayTick() { tickFromDisplay() }
}

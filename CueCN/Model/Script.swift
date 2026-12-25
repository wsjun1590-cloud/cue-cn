import Foundation
import Observation

struct Script: Identifiable, Codable, Hashable {
    var id = UUID()
    var title: String
    var body: String
    /// One talking point per line.
    var points: String = ""
    var pointsLayout: PointsLayout = .off
    var updated = Date()

    var pointList: [String] {
        points
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { line in
                var l = Substring(line)
                while let f = l.first, "-•*–—·".contains(f) { l = l.dropFirst() }
                return l.trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
    }

    var isChinese: Bool {
        TextNormalizer.containsCJK(body)
    }

    /// Counts each Chinese character as 1 字 and each contiguous ASCII word/number as 1 词.
    var spokenUnitCount: Int {
        var count = 0
        var inASCII = false
        for ch in body {
            if TextNormalizer.isCJK(ch) {
                if inASCII { count += 1; inASCII = false }
                count += 1
            } else if ch.isLetter || ch.isNumber {
                inASCII = true
            } else {
                if inASCII { count += 1; inASCII = false }
            }
        }
        if inASCII { count += 1 }
        return count
    }

    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let firstLine = body.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "未命名口播稿" : String(trimmed.prefix(32))
    }

    var preview: String {
        String(body.prefix(120)).replacingOccurrences(of: "\n", with: " ")
    }

    var countLabel: String {
        isChinese ? "\(spokenUnitCount) 字" : "\(spokenUnitCount) 词"
    }

    /// Spoken length at ~330 chars/min for Chinese (~5.5 chars/sec) or 150 wpm for English.
    var durationText: String {
        let rate = isChinese ? 330.0 : 150.0
        let seconds = Int((Double(spokenUnitCount) / rate * 60).rounded())
        if seconds < 60 { return "约 \(seconds) 秒" }
        let m = seconds / 60
        let s = seconds % 60
        if m < 60 { return s > 0 ? "约 \(m) 分 \(s) 秒" : "约 \(m) 分钟" }
        return "约 \(m / 60) 小时 \(m % 60) 分钟"
    }
}

/// All scripts saved locally as JSON in Documents (unlimited scripts, completely free).
@Observable
final class ScriptStore {
    private(set) var scripts: [Script] = []

    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "cuecn.store.io", qos: .utility)
    @ObservationIgnored private let url: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("scripts.json")
    }()

    init() {
        load()
    }

    var sorted: [Script] { scripts.sorted { $0.updated > $1.updated } }

    func script(_ id: UUID) -> Script? { scripts.first { $0.id == id } }

    @discardableResult
    func create(body: String = "", title: String = "") -> Script {
        let s = Script(title: title, body: body)
        scripts.append(s)
        scheduleSave()
        return s
    }

    func update(_ script: Script) {
        guard let i = scripts.firstIndex(where: { $0.id == script.id }) else { return }
        var s = script
        s.updated = Date()
        scripts[i] = s
        scheduleSave()
    }

    func delete(_ ids: [UUID]) {
        scripts.removeAll { ids.contains($0.id) }
        scheduleSave()
    }

    func saveNow() {
        saveWork?.cancel()
        write(scripts)
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let snapshot = scripts
        let work = DispatchWorkItem { [weak self] in self?.write(snapshot) }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func write(_ scripts: [Script]) {
        let url = self.url
        ioQueue.async {
            if let data = try? JSONEncoder().encode(scripts) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func load() {
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([Script].self, from: data) {
            scripts = decoded
        } else {
            scripts = [Script.welcome]
            scheduleSave()
        }
    }
}

extension Script {
    static let welcome = Script(
        title: "欢迎使用灵动提词（点我试拍）",
        body: """
        欢迎使用灵动提词，完全免费、不限文稿数量，支持内置 4K 60帧原生相机直拍与苹果原相机画中画两种方式，都不压缩画质。

        现在直接开口念这段话试试看：在语音跟读模式下，你说完当前句才会往下翻；中途停顿或随性即兴加词，提词框会亮起青灯稳稳停在原地，等你念回正文或跳过一句，四五个字就能自动续跟。

        你也可以随时切到匀速滚屏，直接在底部切换「慢、中、快」三档语速，以及「小、中、大、特」四档字号；轻点提词区随时暂停，拖动顶部把手还能把提词框自由移到屏幕正中或贴近镜头的位置。

        准备开拍时，直接点底部红色按钮录 4K 成片直存相册，或点顶部「画中画」配合苹果原相机录制！
        """,
        points: """
        内置 4K 原画质相机，提词框任意拖动居中
        语音跟读：说完才翻、即兴加词锁位、跳句自动追上
        字号四档 + 滚速三档一键切换，轻点随时暂停
        支持随时切回画中画配合苹果原相机
        """
    )
}

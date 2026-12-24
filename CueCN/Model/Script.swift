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
        DispatchQueue.global(qos: .utility).async {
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
        兄弟们，这就是专为你定制的苹果原相机悬浮提词器，完全免费、不限文稿数量、也不压缩原相机画质。

        现在直接开口念这段话试试看：在语音跟读模式下，你念到哪一句，文字就会自动跟到哪一句；停下来喘口气它会等你，中间忘词重来它也会跟着往回跳。

        你也可以随时切到匀速滚屏，直接在底部点选「慢、中、快」三档语速，以及「小、中、大」三档字体大小；滚屏过程中点击画布就能随时暂停。

        准备开拍时，点右下角「悬浮提词」，把黑色窄条拖到屏幕最顶部紧贴前置摄像头的位置，然后打开 iPhone 原相机直接录 4K 60fps 就行了！
        """,
        points: """
        原相机悬浮提词不损画质
        语音跟读：停顿等待、跳句追上、重读回退
        字体三档 + 滚速三档一键切换
        把悬浮窄条贴在灵动岛正下方录制
        """
    )
}

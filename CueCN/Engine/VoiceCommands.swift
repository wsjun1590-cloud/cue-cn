import Foundation

enum VoiceCommand: Equatable {
    case top
    case backLines(Int)
    case backSentence
    case skipLines(Int)
    case nextSentence
    case skipParagraph
    case nextPoint
    case previousPoint
    case pause
    case resume

    var label: String {
        switch self {
        case .top: return "回到顶部"
        case .backLines(let n): return "回退 \(n) 行"
        case .backSentence: return "重来一句"
        case .skipLines(let n): return "跳过 \(n) 行"
        case .nextSentence: return "下一句"
        case .skipParagraph: return "跳到下一段"
        case .nextPoint: return "下一要点"
        case .previousPoint: return "上一要点"
        case .pause: return "已暂停"
        case .resume: return "继续滚动"
        }
    }
}

/// Spotting spoken commands (Chinese + English) inside the live transcript.
enum VoiceCommands {

    struct Match {
        let command: VoiceCommand
        let end: Int
        let phrase: [String]
        let mightGrow: Bool
    }

    private static let numbers: [String: Int] = [
        "a": 1, "one": 1, "two": 2, "to": 2, "too": 2, "three": 3, "four": 4, "for": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "couple": 2, "few": 3,
        "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5,
    ]

    private static let patterns: [(String, VoiceCommand)] = [
        // Chinese commands
        ("回到顶部", .top), ("从头开始", .top), ("重新开始", .top), ("回到开头", .top),
        ("重来一句", .backSentence), ("上一句", .backSentence), ("再来一遍", .backSentence), ("回退一句", .backSentence),
        ("上一行", .backLines(1)), ("回退一行", .backLines(1)),
        ("下一段", .skipParagraph), ("跳过这段", .skipParagraph),
        ("下一句", .nextSentence), ("跳过这句", .nextSentence),
        ("下一行", .skipLines(1)),
        ("下一要点", .nextPoint), ("下个要点", .nextPoint),
        ("上一要点", .previousPoint), ("上个要点", .previousPoint),
        ("暂停提词", .pause), ("暂停滚动", .pause), ("停止滚动", .pause),
        ("继续提词", .resume), ("继续滚动", .resume), ("恢复滚动", .resume),

        // English commands
        ("back to the top", .top), ("back to top", .top), ("go to the top", .top), ("from the top", .top),
        ("start over", .top), ("start from the beginning", .top), ("back to the beginning", .top),
        ("go back", .backSentence), ("back a sentence", .backSentence), ("previous sentence", .backSentence),
        ("try that again", .backSentence), ("one more time", .backSentence),
        ("previous line", .backLines(1)), ("up a line", .backLines(1)),
        ("skip ahead", .skipParagraph), ("next paragraph", .skipParagraph),
        ("next sentence", .nextSentence), ("skip a sentence", .nextSentence),
        ("next line", .skipLines(1)), ("down a line", .skipLines(1)),
        ("next point", .nextPoint), ("previous point", .previousPoint),
        ("pause prompter", .pause), ("stop scrolling", .pause),
        ("resume prompter", .resume), ("start scrolling", .resume), ("keep scrolling", .resume),
    ]

    private static let tokenPatterns: [([String], VoiceCommand)] = patterns
        .map { (TextNormalizer.tokens($0.0, chineseNumbers: TextNormalizer.containsCJK($0.0)), $0.1) }
        .sorted { $0.0.count > $1.0.count }

    static func find(in hyp: [String], from start: Int) -> Match? {
        guard hyp.count > start else { return nil }
        var best: Match? = nil
        func consider(_ m: Match) {
            if let b = best, (b.end, b.phrase.count) >= (m.end, m.phrase.count) { return }
            best = m
        }
        for i in start..<hyp.count {
            if let m = numberedLines(hyp, at: i) { consider(m) }
            for (pat, cmd) in tokenPatterns where i + pat.count <= hyp.count {
                guard Array(hyp[i..<(i + pat.count)]) == pat else { continue }
                let end = i + pat.count
                let grow = end == hyp.count && (pat.last == "back" || tokenPatterns.contains { other in
                    other.0.count > pat.count && Array(other.0.prefix(pat.count)) == pat
                })
                consider(Match(command: cmd, end: end, phrase: pat, mightGrow: grow))
            }
        }
        return best
    }

    private static func numberedLines(_ hyp: [String], at i: Int) -> Match? {
        // Chinese: "回退 N 行" / "跳过 N 行"
        if i + 3 < hyp.count {
            let prefix2 = hyp[i] + hyp[i + 1]
            if (prefix2 == "回退" || prefix2 == "跳过"),
               let n = numbers[hyp[i + 2]], hyp[i + 3] == "行" {
                let end = i + 4
                return Match(command: prefix2 == "回退" ? .backLines(n) : .skipLines(n),
                             end: end, phrase: Array(hyp[i..<end]), mightGrow: false)
            }
        }

        // English: "(go) back/skip N lines"
        var k = i
        guard k < hyp.count else { return nil }
        if hyp[k] == "go" { k += 1 }
        guard k + 2 < hyp.count else { return nil }
        let verb = hyp[k]
        let backward: Bool
        switch verb {
        case "back", "up": backward = true
        case "skip", "down", "forward": backward = false
        default: return nil
        }
        guard let n = numbers[hyp[k + 1]] else { return nil }
        let unit = hyp[k + 2]
        guard unit == "line" || unit == "lines" else { return nil }
        let end = k + 3
        return Match(command: backward ? .backLines(n) : .skipLines(n), end: end,
                     phrase: Array(hyp[i..<end]), mightGrow: false)
    }

    static func phrase(_ phrase: [String], appearsIn doc: ScriptDocument, near token: Int) -> Bool {
        guard !phrase.isEmpty else { return false }
        let lo = max(0, token - 20)
        let hi = min(doc.tokens.count, token + 40)
        guard hi - lo >= phrase.count else { return false }
        var j = lo
        while j + phrase.count <= hi {
            if Array(doc.tokens[j..<(j + phrase.count)]) == phrase { return true }
            j += 1
        }
        return false
    }
}

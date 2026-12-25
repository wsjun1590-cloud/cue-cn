import Foundation

/// Turns script text and recognizer output into the same comparable token stream.
/// Supports Chinese (character-level with polyphone-aware pinyin homophone folding + Chinese number spelling),
/// English (word-level with English phonetic key + English number spelling), and mixed scripts.
enum TextNormalizer {

    static let fillers: Set<String> = [
        "um", "uh", "uhm", "umm", "erm", "er", "hmm", "mm", "ah", "eh",
        "嗯", "呃", "额", "唉",
    ]

    static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "of", "to", "in", "on", "at", "for", "with", "is", "it",
        "its", "be", "are", "was", "were", "i", "you", "we", "they", "he", "she", "this", "that", "these",
        "those", "my", "your", "our", "me", "do", "does", "did", "not", "no", "yes", "as", "by", "from",
        "if", "then", "just", "like", "have", "has", "had", "will", "can", "all", "what", "which", "who",
        "how", "about", "up", "out", "there", "here", "them", "their", "im", "youre", "dont", "thats",
        "的", "了", "呢", "啊", "吧", "嘛", "呀", "哦", "着", "过", "地", "得",
        "就", "都", "也", "很", "在", "是", "这", "那", "我", "你", "他", "她", "它",
        "们", "一", "个", "有", "和", "与", "把", "被", "给", "让", "从", "到", "里",
    ]

    /// Common Chinese polyphones mapped to normalized fuzzy-pinyin alternatives so homophone
    /// mismatches like "银行/银航", "成长/成章", "重复/充复", "效率/效律" still align cleanly.
    private static let polyphoneAlternates: [String: [String]] = [
        "行": ["xin", "han"],
        "长": ["can", "zan"],
        "重": ["zong", "cong"],
        "率": ["lu", "suai"],
        "还": ["hai", "huan"],
        "得": ["de", "dei"],
        "地": ["di", "de"],
        "了": ["le", "liao"],
        "着": ["ze", "zao", "zuo"],
        "乐": ["le", "yue"],
        "调": ["diao", "tiao"],
        "降": ["jian", "xian"],
        "差": ["ca", "cai", "ci"],
        "传": ["cuan", "zuan"],
        "转": ["zuan"],
        "数": ["su"],
        "发": ["fa"],
        "为": ["wei"],
        "和": ["he", "huo"],
        "应": ["yin"],
        "当": ["dan"],
        "量": ["lian"],
        "模": ["mo", "mu"],
        "度": ["du", "duo"],
        "藏": ["can", "zan"],
        "角": ["jiao", "jue"],
        "校": ["xiao", "jiao"],
        "参": ["can", "sen"],
        "解": ["jie", "xie"],
        "露": ["lu", "lou"],
        "薄": ["bao", "bo"],
        "血": ["xue", "xie"],
        "给": ["gei", "ji"],
        "没": ["mei", "mo"],
        "落": ["luo", "la", "lao"],
        "都": ["dou", "du"],
        "便": ["bian", "pian"],
        "种": ["zong"],
        "空": ["kong"],
        "分": ["fen"],
    ]

    private static let ordinals: [String: String] = [
        "1st": "first", "2nd": "second", "3rd": "third", "4th": "fourth", "5th": "fifth", "6th": "sixth",
        "7th": "seventh", "8th": "eighth", "9th": "ninth", "10th": "tenth", "11th": "eleventh",
        "12th": "twelfth", "13th": "thirteenth", "20th": "twentieth", "21st": "twenty first",
        "30th": "thirtieth", "31st": "thirty first", "100th": "hundredth",
    ]

    private static let symbolWords: [Character: String] = [
        "&": "and", "%": "percent", "+": "plus", "@": "at", "=": "equals", "#": "number",
    ]

    private static let cnDigits: [Character: String] = [
        "0": "零", "1": "一", "2": "二", "3": "三", "4": "四",
        "5": "五", "6": "六", "7": "七", "8": "八", "9": "九",
    ]

    private static let spellOutEN: NumberFormatter = {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US")
        f.numberStyle = .spellOut
        return f
    }()

    private static let spellOutZH: NumberFormatter = {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.numberStyle = .spellOut
        return f
    }()

    private static let lock = NSLock()
    private static var numberCacheEN: [String: [String]] = [:]
    private static var numberCacheZH: [String: [String]] = [:]
    private static var pinyinCache: [String: String] = [:]

    // MARK: - CJK helpers

    static func isCJK(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x20000...0x2A6DF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || v == 0x3007
    }

    static func isCJKToken(_ s: String) -> Bool {
        s.count == 1 && (s.first.map(isCJK) ?? false)
    }

    static func containsCJK(_ s: String) -> Bool {
        s.contains(where: isCJK)
    }

    // MARK: - Tokenization

    static func tokens(_ raw: String, chineseNumbers: Bool? = nil) -> [String] {
        let useCN = chineseNumbers ?? containsCJK(raw)
        var out: [String] = []
        for piece in raw.split(whereSeparator: { $0.isWhitespace }) {
            out.append(contentsOf: tokens(forWord: String(piece), chineseNumbers: useCN))
        }
        return out
    }

    static func tokens(forWord word: String, chineseNumbers: Bool = false) -> [String] {
        var out: [String] = []
        var buffer = ""

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            out.append(contentsOf: tokensForNonCJKRun(buffer, chineseNumbers: chineseNumbers))
            buffer = ""
        }

        for ch in word {
            if isCJK(ch) {
                flushBuffer()
                out.append(ch == "〇" ? "零" : String(ch))
            } else {
                buffer.append(ch)
            }
        }
        flushBuffer()
        return out
    }

    private static func tokensForNonCJKRun(_ rawRun: String, chineseNumbers: Bool) -> [String] {
        var w = rawRun.lowercased()
        w = w.replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")

        var out: [String] = []
        var prefixDollar = false
        var prefixYuan = false
        var suffixPercent = false

        let parts = w.split(whereSeparator: { "-–—/_".contains($0) })
        for partSub in parts {
            var part = String(partSub)
            if part.hasPrefix("$") { prefixDollar = true }
            if part.hasPrefix("¥") || part.hasPrefix("￥") { prefixYuan = true }
            if part.hasSuffix("%") || part.hasSuffix("％") { suffixPercent = true }

            if !chineseNumbers, part.count == 1, let c = part.first, let s = symbolWords[c] {
                out.append(s)
                continue
            }
            if !chineseNumbers, let o = ordinals[part.trimmingCharacters(in: .punctuationCharacters)] {
                out.append(contentsOf: o.split(separator: " ").map(String.init))
                continue
            }

            var cleaned = ""
            let chars = Array(part)
            for (i, c) in chars.enumerated() {
                if c.isLetter || c.isNumber {
                    cleaned.append(c)
                } else if c == "." || c == ",",
                          i > 0, i < chars.count - 1,
                          chars[i - 1].isNumber, chars[i + 1].isNumber {
                    if c == "." { cleaned.append(".") }
                } else if c == ".", i > 0, i < chars.count - 1, chars[i - 1].isLetter, chars[i + 1].isLetter {
                    if !cleaned.isEmpty { out.append(contentsOf: finish(cleaned, chineseNumbers: chineseNumbers)); cleaned = "" }
                } else if c == "&" {
                    if !cleaned.isEmpty { out.append(contentsOf: finish(cleaned, chineseNumbers: chineseNumbers)); cleaned = "" }
                    out.append(chineseNumbers ? "和" : "and")
                }
            }
            part = cleaned
            if part.isEmpty { continue }
            if chineseNumbers && suffixPercent && part.first?.isNumber == true {
                out.append(contentsOf: ["百", "分", "之"])
                out.append(contentsOf: finish(part, chineseNumbers: true))
                suffixPercent = false
            } else {
                out.append(contentsOf: finish(part, chineseNumbers: chineseNumbers))
            }
        }
        if prefixDollar {
            out.append(contentsOf: chineseNumbers ? ["美", "元"] : ["dollars"])
        }
        if prefixYuan {
            out.append("元")
        }
        if suffixPercent {
            out.append(contentsOf: chineseNumbers ? ["百", "分", "之"] : ["percent"])
        }
        return out
    }

    private static func finish(_ part: String, chineseNumbers: Bool) -> [String] {
        let folded = part.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
        if folded.first?.isNumber == true {
            return numberWords(folded, chineseNumbers: chineseNumbers)
        }
        return [folded]
    }

    static func numberWords(_ s: String, chineseNumbers: Bool = false) -> [String] {
        lock.lock()
        if let cached = chineseNumbers ? numberCacheZH[s] : numberCacheEN[s] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        var result: [String] = []
        let digits = s.prefix { $0.isNumber || $0 == "." }
        let suffix = s.dropFirst(digits.count)

        if chineseNumbers {
            if !digits.contains("."), digits.count == 4, let iv = Int(digits), (1900...2099).contains(iv) {
                result = digits.compactMap { cnDigits[$0] }
            } else if digits.contains("."), Double(digits) != nil, digits.count <= 15 {
                let parts = digits.split(separator: ".", maxSplits: 1)
                let intStr = String(parts[0])
                let fracStr = parts.count > 1 ? String(parts[1]) : ""
                if let iv = Int(intStr), let spelled = spellOutZH.string(from: NSNumber(value: iv)) {
                    result.append(contentsOf: normalizeSpelledChineseNumber(spelled, value: iv))
                } else {
                    result.append(contentsOf: intStr.compactMap { cnDigits[$0] })
                }
                result.append("点")
                result.append(contentsOf: fracStr.compactMap { cnDigits[$0] })
            } else if let iv = Int(digits), digits.count <= 12,
                      let spelled = spellOutZH.string(from: NSNumber(value: iv)) {
                result = normalizeSpelledChineseNumber(spelled, value: iv)
            } else {
                result = digits.compactMap { cnDigits[$0] }
            }
        } else {
            if let value = Double(digits), digits.count <= 15 {
                let spelled: String?
                if digits.contains(".") {
                    spelled = spellOutEN.string(from: NSNumber(value: value))
                } else if let iv = Int(digits) {
                    spelled = spellOutEN.string(from: NSNumber(value: iv))
                } else {
                    spelled = nil
                }
                if let spelled {
                    result = spelled
                        .replacingOccurrences(of: "-", with: " ")
                        .split(separator: " ")
                        .map(String.init)
                } else {
                    result = [String(digits)]
                }
            } else {
                result = [String(digits)]
            }
        }

        if !suffix.isEmpty { result.append(String(suffix)) }

        lock.lock()
        if chineseNumbers { numberCacheZH[s] = result } else { numberCacheEN[s] = result }
        lock.unlock()
        return result
    }

    private static func normalizeSpelledChineseNumber(_ spelled: String, value: Int) -> [String] {
        var chars = spelled.filter(isCJK).map { $0 == "〇" ? "零" : String($0) }
        // Natural Chinese says "十二" instead of "一十二" for 10...19.
        if (10...19).contains(value), chars.count >= 2, chars[0] == "一", chars[1] == "十" {
            chars.removeFirst()
        }
        return chars
    }

    // MARK: - Phonetic keys (Chinese Pinyin + Polyphones + English)

    static func phonetic(_ token: String) -> String {
        if token.isEmpty { return token }
        if isCJKToken(token) {
            return chinesePinyinKey(token)
        }
        if token.first?.isNumber == true { return token }
        return englishPhonetic(token)
    }

    /// All normalized pinyin keys for a CJK character (including common polyphone readings).
    static func chinesePinyinKeys(_ charStr: String, primary: String) -> [String] {
        if let alts = polyphoneAlternates[charStr] {
            if alts.contains(primary) { return alts }
            return [primary] + alts
        }
        return [primary]
    }

    /// Compares two CJK characters by normalized pinyin (including polyphones and l/n Southern Mandarin tolerance).
    static func chinesePhoneticSimilarity(_ a: String, _ ap: String, _ b: String, _ bp: String) -> Float {
        let keysA = chinesePinyinKeys(a, primary: ap)
        let keysB = chinesePinyinKeys(b, primary: bp)
        for ka in keysA where !ka.isEmpty {
            for kb in keysB where !kb.isEmpty {
                if ka == kb { return 0.85 }
            }
        }
        // Soft l/n initial swap tolerance (e.g. "蓝/南", "力/逆") scored lower than exact homophones.
        for ka in keysA where ka.count >= 2 {
            let fa = ka.first!
            guard fa == "l" || fa == "n" else { continue }
            let swapped = (fa == "l" ? "n" : "l") + ka.dropFirst()
            for kb in keysB where kb == swapped {
                return 0.72
            }
        }
        if ap.count >= 3 && bp.count >= 3 && ap.first == bp.first && editSimilarity(ap, bp) >= 0.75 {
            return 0.55
        }
        return 0
    }

    private static func chinesePinyinKey(_ charStr: String) -> String {
        lock.lock()
        if let cached = pinyinCache[charStr] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let raw = charStr
            .applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false)?
            .lowercased()
            .filter(\.isLetter) ?? charStr

        var key = raw
        if key.hasPrefix("zh") {
            key = "z" + key.dropFirst(2)
        } else if key.hasPrefix("ch") {
            key = "c" + key.dropFirst(2)
        } else if key.hasPrefix("sh") {
            key = "s" + key.dropFirst(2)
        }
        if key.hasSuffix("ang") || key.hasSuffix("eng") || key.hasSuffix("ing") {
            key = String(key.dropLast())
        }

        lock.lock()
        pinyinCache[charStr] = key
        lock.unlock()
        return key
    }

    private static func englishPhonetic(_ token: String) -> String {
        var s = Array(token)
        var out: [Character] = []
        var i = 0
        func at(_ k: Int) -> Character? { k >= 0 && k < s.count ? s[k] : nil }

        let str = String(s)
        if str.hasPrefix("kn") || str.hasPrefix("gn") || str.hasPrefix("pn") || str.hasPrefix("wr") {
            s.removeFirst()
        } else if str.hasPrefix("x") {
            s[0] = "s"
        } else if str.hasPrefix("wh") {
            s.remove(at: 1)
        }

        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        while i < s.count {
            let c = s[i]
            let next = at(i + 1)
            var emit: Character? = nil
            switch c {
            case "a", "e", "i", "o", "u", "y":
                if i == 0 { emit = "a" }
            case "b":
                if !(i == s.count - 1 && at(i - 1) == "m") { emit = "b" }
            case "c":
                if next == "h" { emit = "x"; i += 1 }
                else if let n = next, "eiy".contains(n) { emit = "s" }
                else { emit = "k" }
            case "d":
                if next == "g", let n2 = at(i + 2), "eiy".contains(n2) { emit = "j"; i += 1 }
                else { emit = "t" }
            case "g":
                if next == "h" {
                    i += 1
                } else if next == "n" && (i + 2 == s.count) {
                    // silent
                } else if let n = next, "eiy".contains(n) { emit = "j" }
                else { emit = "k" }
            case "h":
                if let p = at(i - 1), !vowels.contains(p) { break }
                if let n = next, vowels.contains(n) { emit = "h" }
            case "k":
                if at(i - 1) != "c" { emit = "k" }
            case "p":
                if next == "h" { emit = "f"; i += 1 } else { emit = "p" }
            case "q": emit = "k"
            case "s":
                if next == "h" { emit = "x"; i += 1 }
                else if next == "c", at(i + 2) == "h" { out.append("s"); emit = "k"; i += 2 }
                else { emit = "s" }
            case "t":
                if next == "h" { emit = "0"; i += 1 }
                else if next == "i", let n2 = at(i + 2), n2 == "o" || n2 == "a" { emit = "x" }
                else { emit = "t" }
            case "v": emit = "f"
            case "w":
                if let n = next, vowels.contains(n) { emit = "w" }
            case "x": if out.last != "k" { out.append("k") }; emit = "s"
            case "z": emit = "s"
            default: emit = c
            }
            if let e = emit, out.last != e { out.append(e) }
            i += 1
        }
        return String(out)
    }

    static func editSimilarity(_ a: String, _ b: String) -> Float {
        if a == b { return 1 }
        let x = Array(a.utf8), y = Array(b.utf8)
        if x.isEmpty || y.isEmpty { return 0 }
        if abs(x.count - y.count) > max(x.count, y.count) / 2 { return 0 }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &cur)
        }
        let d = prev[y.count]
        return 1 - Float(d) / Float(max(x.count, y.count))
    }
}

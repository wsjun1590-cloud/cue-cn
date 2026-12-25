import Foundation

/// A script parsed once into display units (`Word`) and comparable match tokens.
/// - For English text, each whitespace-delimited word is one `Word` with `spaceBefore: true`.
/// - For Chinese/CJK text, each Han character is its own `Word` with `spaceBefore: false` so lines
///   wrap smoothly at any character boundary and spoken words fade character-by-character, while
///   punctuation stays glued to its neighbor (no orphaned commas/periods at line start).
final class ScriptDocument {

    enum Break: UInt8, Comparable {
        case none, line, paragraph
        static func < (a: Break, b: Break) -> Bool { a.rawValue < b.rawValue }
    }

    struct Word {
        var text: String
        let breakBefore: Break
        /// Whether a visual space separates this display unit from the previous one on the same line.
        let spaceBefore: Bool
        /// Match tokens produced by this display unit (may be empty for pure punctuation).
        let tokenRange: Range<Int>
    }

    let isChinese: Bool
    let words: [Word]
    let tokens: [String]
    let phonetics: [String]
    /// How much a match on this token counts. Rare words / content characters weigh more than stopwords.
    let weights: [Float]
    let isStopword: [Bool]
    /// Display unit that owns each token.
    let tokenToWord: [Int]
    /// Word indices where sentences / paragraphs begin (sorted).
    let sentenceStarts: [Int]
    let paragraphStarts: [Int]
    /// Token indices where sentences begin.
    let sentenceStartTokens: Set<Int>

    private let trigramIndex: [Int: [Int32]]
    private let bigramIndex: [Int: [Int32]]

    var isEmpty: Bool { words.isEmpty }

    private static let cjkOpenPunct: Set<Character> = ["“", "‘", "（", "【", "《", "「", "『"]
    private static let cjkClosePunct: Set<Character> = ["，", "。", "！", "？", "；", "：", "、", "”", "’", "）", "】", "》", "」", "』", "…", "～"]
    private static let sentenceEndChars: Set<Character> = [".", "!", "?", "。", "！", "？"]

    init(text: String) {
        // Strip invisible zero-width / BOM Unicode scalars BEFORE grapheme clustering
        // (ZWJ/ZWNJ attach to preceding Characters in Swift if filtered at Character level).
        let cleanText = String(text.unicodeScalars.filter { s in
            let v = s.value
            return v != 0x200B && v != 0x200C && v != 0x200D && v != 0xFEFF
        })
        let isCN = TextNormalizer.containsCJK(cleanText)
        self.isChinese = isCN

        var words: [Word] = []
        var tokens: [String] = []
        var tokenToWord: [Int] = []
        var sentenceStarts: [Int] = []
        var paragraphStarts: [Int] = []

        var pendingBreak: Break = .paragraph
        var hadSpace = false
        var newSentence = true
        var newlineRun = 0
        var pendingPrefix = ""
        var asciiBuffer = ""

        func emitWord(_ raw: String) {
            let fullText = pendingPrefix + raw
            pendingPrefix = ""
            guard !fullText.isEmpty else { return }
            let toks = TextNormalizer.tokens(forWord: fullText, chineseNumbers: isCN)
            let start = tokens.count
            tokens.append(contentsOf: toks)
            let wi = words.count
            for _ in toks { tokenToWord.append(wi) }
            let brk: Break = words.isEmpty ? .none : pendingBreak
            let space = (brk == .none && !words.isEmpty) ? hadSpace : false
            if words.isEmpty || pendingBreak == .paragraph { paragraphStarts.append(wi) }
            if newSentence || pendingBreak != .none { sentenceStarts.append(wi) }
            words.append(Word(text: fullText, breakBefore: brk, spaceBefore: space, tokenRange: start..<tokens.count))

            if let last = fullText.last(where: { !"\"'”’)]）】》」』".contains($0) }),
               Self.sentenceEndChars.contains(last) {
                newSentence = true
            } else {
                newSentence = false
            }
            pendingBreak = .none
            hadSpace = false
        }

        func flushASCII() {
            guard !asciiBuffer.isEmpty else { return }
            let buf = asciiBuffer
            asciiBuffer = ""
            emitWord(buf)
        }

        for ch in cleanText {
            if ch == "\n" || ch == "\r" || ch == "\u{2028}" || ch == "\u{2029}" {
                flushASCII()
                if !pendingPrefix.isEmpty { emitWord("") }
                newlineRun += 1
                pendingBreak = newlineRun >= 2 ? .paragraph : max(pendingBreak, .line)
                hadSpace = false
            } else if ch.isWhitespace {
                flushASCII()
                hadSpace = true
            } else if Self.cjkOpenPunct.contains(ch) {
                flushASCII()
                if newlineRun > 0 { newlineRun = 0 }
                pendingPrefix.append(ch)
            } else if Self.cjkClosePunct.contains(ch) {
                flushASCII()
                if newlineRun > 0 { newlineRun = 0 }
                // Glue closing punctuation onto the preceding display unit on the same line.
                if !words.isEmpty && pendingBreak == .none && !hadSpace {
                    words[words.count - 1].text.append(ch)
                    if Self.sentenceEndChars.contains(ch) { newSentence = true }
                } else {
                    emitWord(String(ch))
                }
            } else if TextNormalizer.isCJK(ch) {
                flushASCII()
                if newlineRun > 0 { newlineRun = 0 }
                emitWord(String(ch))
            } else {
                if newlineRun > 0 { newlineRun = 0 }
                asciiBuffer.append(ch)
            }
        }
        flushASCII()
        if !pendingPrefix.isEmpty { emitWord("") }

        self.words = words
        self.tokens = tokens
        self.tokenToWord = tokenToWord
        self.sentenceStarts = sentenceStarts
        self.paragraphStarts = paragraphStarts
        self.phonetics = tokens.map(TextNormalizer.phonetic)
        self.sentenceStartTokens = Set(sentenceStarts.compactMap { w in
            words[w].tokenRange.isEmpty ? nil : words[w].tokenRange.lowerBound
        })

        var df: [String: Int] = [:]
        for t in tokens { df[t, default: 0] += 1 }
        let n = Float(max(tokens.count, 1))
        var weights: [Float] = []
        var stop: [Bool] = []
        weights.reserveCapacity(tokens.count)
        for t in tokens {
            let isStop = TextNormalizer.stopwords.contains(t)
            stop.append(isStop)
            let isCJKChar = TextNormalizer.isCJKToken(t)
            if isStop || (!isCJKChar && t.count <= 2) {
                weights.append(0.4)
            } else {
                let freq = Float(df[t] ?? 1) / n
                let idf = min(1, max(0, -log10(freq) / 3))
                weights.append(isCJKChar ? (0.65 + 0.35 * idf) : (0.6 + 0.4 * idf))
            }
        }
        self.weights = weights
        self.isStopword = stop

        var tri: [Int: [Int32]] = [:]
        var bi: [Int: [Int32]] = [:]
        if tokens.count >= 2 {
            for i in 0..<(tokens.count - 1) {
                bi[Self.gramKey(tokens[i], tokens[i + 1]), default: []].append(Int32(i))
                if i + 2 < tokens.count {
                    tri[Self.gramKey(tokens[i], tokens[i + 1], tokens[i + 2]), default: []].append(Int32(i))
                }
            }
        }
        self.trigramIndex = tri
        self.bigramIndex = bi
    }

    static func gramKey(_ a: String, _ b: String, _ c: String = "") -> Int {
        var h = Hasher()
        h.combine(a); h.combine(b); h.combine(c)
        return h.finalize()
    }

    /// Token positions where the spoken phrase plausibly occurs anywhere in the script.
    func candidates(for spoken: [String], limit: Int = 40) -> [Int] {
        var votes: [Int: Int] = [:]
        if spoken.count >= 3 {
            for i in 0..<(spoken.count - 2) {
                let key = Self.gramKey(spoken[i], spoken[i + 1], spoken[i + 2])
                guard let hits = trigramIndex[key], hits.count < 200 else { continue }
                for h in hits { votes[Int(h) - i, default: 0] += 3 }
            }
        }
        if spoken.count >= 2 {
            for i in 0..<(spoken.count - 1) {
                if TextNormalizer.stopwords.contains(spoken[i]) && TextNormalizer.stopwords.contains(spoken[i + 1]) { continue }
                let key = Self.gramKey(spoken[i], spoken[i + 1])
                guard let hits = bigramIndex[key], hits.count < 200 else { continue }
                for h in hits { votes[Int(h) - i, default: 0] += 1 }
            }
        }
        return votes
            .filter { $0.value >= 3 }
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map { max(0, $0.key) }
    }

    // MARK: - Navigation helpers (word indices)

    func wordIndex(forToken t: Int) -> Int {
        if tokens.isEmpty { return 0 }
        if t >= tokenToWord.count { return words.count }
        return tokenToWord[max(0, t)]
    }

    func tokenIndex(forWord w: Int) -> Int {
        if w >= words.count { return tokens.count }
        var i = max(0, w)
        while i < words.count {
            if !words[i].tokenRange.isEmpty { return words[i].tokenRange.lowerBound }
            i += 1
        }
        return tokens.count
    }

    func sentenceStart(containing w: Int) -> Int {
        lastStart(in: sentenceStarts, atOrBefore: w)
    }

    func previousSentenceStart(before w: Int) -> Int {
        lastStart(in: sentenceStarts, atOrBefore: w - 1)
    }

    func nextSentenceStart(after w: Int) -> Int {
        firstStart(in: sentenceStarts, after: w) ?? words.count
    }

    func nextParagraphStart(after w: Int) -> Int {
        firstStart(in: paragraphStarts, after: w) ?? words.count
    }

    private func lastStart(in arr: [Int], atOrBefore w: Int) -> Int {
        var lo = 0, hi = arr.count - 1, best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if arr[mid] <= w { best = arr[mid]; lo = mid + 1 } else { hi = mid - 1 }
        }
        return best
    }

    private func firstStart(in arr: [Int], after w: Int) -> Int? {
        var lo = 0, hi = arr.count - 1
        var best: Int? = nil
        while lo <= hi {
            let mid = (lo + hi) / 2
            if arr[mid] > w { best = arr[mid]; hi = mid - 1 } else { lo = mid + 1 }
        }
        return best
    }

    // MARK: - Recognizer hints

    private func joinWords(_ range: Range<Int>) -> String {
        var s = ""
        for i in range {
            if i > range.lowerBound && words[i].spaceBefore { s.append(" ") }
            s.append(words[i].text)
        }
        return s
    }

    /// Short phrases and jargon just ahead of word `w`, used to bias Apple's recognizer.
    func upcomingContext(from w: Int, words count: Int = 60) -> [String] {
        let lo = max(0, w - 4), hi = min(words.count, w + count)
        guard lo < hi else { return [] }
        func clean(_ w: Word) -> String { w.text.trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }
        var out: [String] = [], seen = Set<String>()

        if isChinese {
            // Pull 2-4 char Chinese chunks & embedded English terms (e.g. "OpenAI", "算力成本").
            var i = lo
            while i < hi {
                let c = clean(words[i])
                if !TextNormalizer.containsCJK(c), c.count >= 2, seen.insert(c.lowercased()).inserted {
                    out.append(c)
                }
                if i + 4 <= hi {
                    let chunk = (i..<(i + 4)).map { clean(words[$0]) }.joined()
                    if chunk.count >= 3 && chunk.count <= 8 && TextNormalizer.containsCJK(chunk) {
                        if seen.insert(chunk).inserted { out.append(chunk) }
                    }
                }
                i += 2
            }
            return Array(out.prefix(50))
        }

        for i in lo..<hi {
            let c = clean(words[i])
            let r = words[i].tokenRange
            guard c.count >= 3, r.count == 1, !isStopword[r.lowerBound] else { continue }
            if seen.insert(c.lowercased()).inserted { out.append(c) }
        }
        var i = lo
        while i + 3 <= hi {
            out.append((i..<i + 3).map { clean(words[$0]) }.joined(separator: " "))
            i += 2
        }
        return out
    }

    func distinctiveWords(limit: Int) -> [String] {
        var seen = Set<String>()
        func clean(_ w: Word) -> String { w.text.trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }

        if isChinese {
            var out: [String] = []
            // Pick embedded English proper nouns + short 2-3 char Chinese bigrams.
            for w in words {
                let c = clean(w)
                if !TextNormalizer.containsCJK(c), c.count >= 2, c.allSatisfy({ $0.isLetter || $0.isNumber }) {
                    if seen.insert(c.lowercased()).inserted { out.append(c) }
                }
            }
            var i = 0
            while i + 2 <= words.count && out.count < limit {
                let a = clean(words[i]), b = clean(words[i + 1])
                if TextNormalizer.isCJKToken(a) && TextNormalizer.isCJKToken(b)
                    && !TextNormalizer.stopwords.contains(a) && !TextNormalizer.stopwords.contains(b) {
                    let pair = a + b
                    if seen.insert(pair).inserted { out.append(pair) }
                }
                i += 2
            }
            return Array(out.prefix(limit))
        }

        let sentenceSet = Set(sentenceStarts)
        var names = Set<String>()
        for (i, w) in words.enumerated() where !sentenceSet.contains(i) {
            let c = clean(w)
            if c.count >= 2, c.first!.isUppercase, c.allSatisfy(\.isLetter) { names.insert(c.lowercased()) }
        }
        var out: [(String, Float)] = []
        for w in words {
            let r = w.tokenRange
            guard r.count == 1, !isStopword[r.lowerBound] else { continue }
            let c = clean(w)
            let key = c.lowercased()
            let isName = names.contains(key)
            guard c.count >= (isName ? 2 : 4), c.allSatisfy({ $0.isLetter || $0 == "'" }) else { continue }
            if seen.insert(key).inserted {
                out.append((c, weights[r.lowerBound] + (isName ? 1 : 0)))
            }
        }
        return out.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    func sentences(limit: Int) -> [String] {
        var out: [String] = []
        let starts = sentenceStarts + [words.count]
        for k in 0..<(starts.count - 1) where out.count < limit {
            let s = joinWords(starts[k]..<starts[k + 1])
            if !s.isEmpty { out.append(s) }
        }
        return out
    }
}

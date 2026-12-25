import Foundation

/// Keeps track of where you are in the script from what the recognizer hears.
///
/// Built for real Chinese/English teleprompting with spontaneous ad-libbing:
/// - Weighted Smith–Waterman local alignment with Chinese polyphone/pinyin homophone forgiveness
///   and English phonetic/fuzzy spelling forgiveness.
/// - Tracks content-token matches (`C`) separately from stopwords so everyday filler chatter
///   ("就是/这个/所以/其实") can never trigger false advances.
/// - Explicit Ad-Lib Hold state (`isAdLibbing`): when the speaker goes off-script to improvise,
///   the prompter locks cleanly in place and raises the re-anchor bar so stray shared keywords
///   don't cause premature jumps; once the speaker resumes the matching script line (even after
///   skipping ahead), it re-anchors within 4–5 characters (~0.7–0.9s) and resumes smoothly.
final class SpeechAligner {

    struct Tuning {
        var tailLength = 10
        var behind = 45
        var ahead = 90
        var mismatch: Float = -0.4
        var gapSpoken: Float = 0.4
        var gapScript: Float = 0.3
        var gapScriptStopword: Float = 0.12
        var lostAfterTokens = 7
    }

    let doc: ScriptDocument
    var tuning = Tuning()

    /// Index of the next token to read.
    private(set) var position: Int = 0
    /// True while the speaker appears to be improvising off-script and the prompter is holding position.
    private(set) var isAdLibbing: Bool = false

    private var hypBase = 0
    private var lastMatchCount = 0
    private var lastSeenUsableCount = 0
    private var consecutiveMisses = 0
    private(set) var lastScore: Float = 0
    private(set) var heardTokens: [Int] = []
    private var pendingJump: Int?

    init(doc: ScriptDocument) {
        self.doc = doc
        if doc.isChinese {
            // Chinese has ~1.8x more tokens per sentence than English; look ~3 sentences ahead
            // so skipping 1–3 sentences catches up within 4–5 spoken characters (~0.8s).
            tuning.tailLength = 16
            tuning.behind = 60
            tuning.ahead = 160
            tuning.lostAfterTokens = 8
        }
    }

    var wordPosition: Int { doc.wordIndex(forToken: position) }

    func move(toToken t: Int, hypothesisCount: Int) {
        position = min(max(0, t), doc.tokens.count)
        hypBase = hypothesisCount
        lastMatchCount = 0
        lastSeenUsableCount = 0
        consecutiveMisses = 0
        isAdLibbing = false
        pendingJump = nil
    }

    func newUtterance() {
        hypBase = 0
        lastMatchCount = 0
        lastSeenUsableCount = 0
        pendingJump = nil
        // Preserve `isAdLibbing` across utterance recycles so long ad-libs stay safely locked
        // until the speaker genuinely re-anchors on the script.
    }

    /// Feed the recognizer's full current hypothesis. Returns true when the place changed.
    @discardableResult
    func update(hypothesis: [String]) -> Bool {
        guard !doc.tokens.isEmpty, hypothesis.count > hypBase else { return false }
        let usable = hypothesis[hypBase...].filter { !TextNormalizer.fillers.contains($0) }
        guard !usable.isEmpty else { return false }

        let newlySpoken = max(0, usable.count - lastSeenUsableCount)
        lastSeenUsableCount = usable.count

        let tail = Array(usable.suffix(tuning.tailLength))
        let spoken = tail.map { SpokenToken(text: $0, phonetic: TextNormalizer.phonetic($0), isCJK: TextNormalizer.isCJKToken($0)) }

        // Enter ad-lib hold after enough consecutive unmatched tokens (4 CJK chars / 3 EN words).
        let adLibTrigger = doc.isChinese ? 4 : 3
        let prospectiveMisses = consecutiveMisses + newlySpoken
        let effectiveAdLib = isAdLibbing || (prospectiveMisses >= adLibTrigger && usable.count - lastMatchCount >= adLibTrigger)

        let lo = max(0, position - tuning.behind)
        let hi = min(doc.tokens.count, position + tuning.ahead)
        let local = align(spoken, lo: lo, hi: hi, strict: false, adLib: effectiveAdLib)
        var best = local.normal
        if !effectiveAdLib, let single = local.single, single.adjusted > (best?.adjusted ?? -.infinity) {
            if pendingJump == single.next {
                best = single
            } else {
                pendingJump = single.next
            }
        } else {
            pendingJump = nil
        }

        // Far re-anchor search (for skipping 3+ sentences or jumping far ahead after ad-libbing).
        if best == nil, usable.count - lastMatchCount >= tuning.lostAfterTokens, tail.count >= (doc.isChinese ? 6 : 4) {
            for c in doc.candidates(for: tail, limit: 12) {
                let clo = max(0, c - 4)
                let chi = min(doc.tokens.count, c + tail.count + 16)
                if clo >= lo && chi <= hi { continue }
                if let r = align(spoken, lo: clo, hi: chi, strict: true, adLib: effectiveAdLib).normal,
                   r.adjusted > (best?.adjusted ?? -.infinity) {
                    best = r
                }
            }
        }

        guard let found = best else {
            consecutiveMisses = prospectiveMisses
            if consecutiveMisses >= adLibTrigger {
                isAdLibbing = true
            }
            return false
        }

        let delta = found.next - position
        if delta < 0 && delta >= -2 {
            // Tiny recognizer jitter near current spot — don't move, and don't enter ad-lib if still matching tightly.
            if found.rowBack == 0 && found.matches >= 2 {
                lastMatchCount = usable.count
                consecutiveMisses = 0
            }
            return false
        }
        if delta == 0 {
            if found.rowBack == 0 && found.matches >= 2 {
                lastMatchCount = usable.count
                consecutiveMisses = 0
                if isAdLibbing && found.matches >= 4 && found.contentMatches >= 2 {
                    isAdLibbing = false
                }
            } else {
                consecutiveMisses = prospectiveMisses
                if consecutiveMisses >= adLibTrigger { isAdLibbing = true }
            }
            return false
        }

        if found.single { pendingJump = nil }
        lastMatchCount = usable.count
        lastScore = found.score
        consecutiveMisses = 0
        isAdLibbing = false
        position = found.next
        heardTokens = found.heard
        return true
    }

    // MARK: - Alignment

    private struct SpokenToken {
        let text: String
        let phonetic: String
        let isCJK: Bool
    }

    private struct Candidate {
        let next: Int
        let score: Float
        let matches: Int
        let contentMatches: Int
        let recent: Float
        let adjusted: Float
        let rowBack: Int
        var single = false
        var heard: [Int] = []
        var cell = 0
    }

    private enum Step: UInt8 {
        case start, match, mismatch, extraSpoken, skippedScript
        case mergedSpoken
        case mergedScript
        var isMatch: Bool { self == .match || self == .mergedSpoken || self == .mergedScript }
    }

    private static func alike(_ a: String, _ ap: String, _ b: String, _ bp: String) -> Float {
        if a == b { return 1 }
        if (a == "两" && b == "二") || (a == "二" && b == "两") { return 0.9 }
        let aCJK = TextNormalizer.isCJKToken(a)
        let bCJK = TextNormalizer.isCJKToken(b)
        if aCJK && bCJK {
            return TextNormalizer.chinesePhoneticSimilarity(a, ap, b, bp)
        }
        if aCJK != bCJK { return 0 }
        if ap.count >= 2 && ap == bp { return a.first == b.first ? 0.85 : 0.75 }
        if a.count >= 4 && b.count >= 4 && TextNormalizer.editSimilarity(a, b) >= 0.75 { return 0.7 }
        if ap.count >= 4 && bp.count >= 4 && TextNormalizer.editSimilarity(ap, bp) >= 0.75 { return 0.6 }
        return 0
    }

    private func similarity(_ s: SpokenToken, _ j: Int, isLast: Bool) -> Float {
        let t = doc.tokens[j]
        let base = Self.alike(s.text, s.phonetic, t, doc.phonetics[j])
        if base > 0 { return base }
        if s.isCJK || TextNormalizer.isCJKToken(t) { return 0 }
        if s.phonetic.count == 1 && s.phonetic == doc.phonetics[j] && t.count >= 2
            && !doc.isStopword[j] && !TextNormalizer.stopwords.contains(s.text) {
            return 0.6
        }
        if isLast && s.text.count >= 3 && t.hasPrefix(s.text) { return 0.6 }
        if s.text.count >= 3 && t.count >= 3 && (t.hasPrefix(s.text) || s.text.hasPrefix(t)) && abs(t.count - s.text.count) <= 2 {
            return 0.65
        }
        return 0
    }

    private func mergedSpokenSimilarity(_ merged: SpokenToken, _ j: Int) -> Float {
        let t = doc.tokens[j]
        guard !merged.isCJK, !TextNormalizer.isCJKToken(t),
              t.count >= 5, abs(merged.text.count - t.count) <= 3, merged.text.first == t.first else { return 0 }
        return Self.alike(merged.text, merged.phonetic, t, doc.phonetics[j])
    }

    private func mergedScriptSimilarity(_ s: SpokenToken, _ j: Int) -> Float {
        let a = doc.tokens[j - 1], b = doc.tokens[j]
        guard !s.isCJK, !TextNormalizer.isCJKToken(a), !TextNormalizer.isCJKToken(b),
              s.text.count >= 5, s.text.first == a.first, b.count >= 2,
              !doc.isStopword[j - 1], !doc.isStopword[j],
              abs(s.text.count - (a.count + b.count)) <= 2 else { return 0 }
        let merged = a + b
        if s.text == merged { return 1 }
        return TextNormalizer.editSimilarity(s.text, merged) >= 0.8 ? 0.7 : 0
    }

    private func align(_ spoken: [SpokenToken], lo: Int, hi: Int, strict: Bool, adLib: Bool) -> (normal: Candidate?, single: Candidate?) {
        let m = spoken.count
        let L = hi - lo
        guard m > 0, L > 0 else { return (nil, nil) }
        let w = L + 1
        var H = [Float](repeating: 0, count: (m + 1) * w)
        var M = [Int16](repeating: 0, count: (m + 1) * w)
        // Number of matched non-stopword (content) tokens along the path.
        var C = [Int16](repeating: 0, count: (m + 1) * w)
        var R = [Float](repeating: 0, count: (m + 1) * w)
        var S = [Int32](repeating: -1, count: (m + 1) * w)
        var O = [Step](repeating: .start, count: (m + 1) * w)
        var P = [Int16](repeating: 0, count: (m + 1) * w)
        var K = [Int16](repeating: 0, count: (m + 1) * w)
        // Track matches & extra spoken tokens strictly at/past `position` so high score from
        // the previous sentence cannot let a single stray char at the start of an ad-lib pull ahead.
        var AP = [Int16](repeating: 0, count: (m + 1) * w)
        var AC = [Int16](repeating: 0, count: (m + 1) * w)
        var AE = [Int16](repeating: 0, count: (m + 1) * w)
        // Consecutive inline skip / extra-spoken runs: capped so a high-scoring previous sentence
        // cannot tunnel across 10–30 skipped/off-script tokens and masquerade as a match later on.
        var KS = [Int16](repeating: 0, count: (m + 1) * w)
        var ES = [Int16](repeating: 0, count: (m + 1) * w)
        let maxInlineSkip: Int16 = doc.isChinese ? 5 : 4
        let maxInlineExtra: Int16 = doc.isChinese ? 5 : 4
        let recentFrom = m - (doc.isChinese ? 4 : 3)
        let tn = tuning

        let merged: [SpokenToken?] = (0..<m).map { k in
            guard k >= 1, !spoken[k - 1].isCJK, !spoken[k].isCJK else { return nil }
            let text = spoken[k - 1].text + spoken[k].text
            return SpokenToken(text: text, phonetic: TextNormalizer.phonetic(text), isCJK: false)
        }

        for i in 1...m {
            let s = spoken[i - 1]
            let isLast = i == m
            let row = i * w, prev = (i - 1) * w
            for j in 1...L {
                let ti = lo + j - 1
                let sim = similarity(s, ti, isLast: isLast)
                let diagScore = sim > 0 ? sim * doc.weights[ti] : tn.mismatch
                let diag: Float = (sim > 0 || ES[prev + j - 1] < maxInlineExtra)
                    ? (H[prev + j - 1] + diagScore)
                    : -1
                let up: Float = ES[prev + j] < maxInlineExtra
                    ? (H[prev + j] - tn.gapSpoken)
                    : -1
                let left: Float = KS[row + j - 1] < maxInlineSkip
                    ? (H[row + j - 1] - (doc.isStopword[ti] ? tn.gapScriptStopword : tn.gapScript))
                    : -1
                var best: Float = 0
                var matches: Int16 = 0
                var content: Int16 = 0
                var recent: Float = 0
                var start: Int32 = -1
                var op = Step.start
                if diag > best {
                    best = diag
                    let isMatch = sim > 0
                    matches = M[prev + j - 1] + (isMatch ? 1 : 0)
                    content = C[prev + j - 1] + (isMatch && !doc.isStopword[ti] ? 1 : 0)
                    recent = R[prev + j - 1] + (isMatch && i > recentFrom ? diagScore : 0)
                    start = S[prev + j - 1] >= 0 ? S[prev + j - 1] : (isMatch ? Int32(ti) : -1)
                    op = isMatch ? .match : .mismatch
                }
                if up > best {
                    best = up; matches = M[prev + j]; content = C[prev + j]
                    recent = R[prev + j]; start = S[prev + j]; op = .extraSpoken
                }
                if left > best {
                    best = left; matches = M[row + j - 1]; content = C[row + j - 1]
                    recent = R[row + j - 1]; start = S[row + j - 1]; op = .skippedScript
                }
                var from = -1
                if i >= 2, let mg = merged[i - 1] {
                    let sim2 = mergedSpokenSimilarity(mg, ti)
                    if sim2 > 0 {
                        let src = (i - 2) * w + j - 1
                        let gain = sim2 * doc.weights[ti]
                        if H[src] + gain > best {
                            best = H[src] + gain; op = .mergedSpoken; from = src
                            matches = M[src] + 1
                            content = C[src] + (doc.isStopword[ti] ? 0 : 1)
                            recent = R[src] + (i > recentFrom ? gain : 0)
                            start = S[src] >= 0 ? S[src] : Int32(ti)
                        }
                    }
                }
                if j >= 2 {
                    let sim2 = mergedScriptSimilarity(s, ti)
                    if sim2 > 0 {
                        let src = prev + j - 2
                        let gain = sim2 * (doc.weights[ti - 1] + doc.weights[ti]) * 0.8
                        if H[src] + gain > best {
                            best = H[src] + gain; op = .mergedScript; from = src
                            matches = M[src] + 1
                            content = C[src] + 1
                            recent = R[src] + (i > recentFrom ? gain : 0)
                            start = S[src] >= 0 ? S[src] : Int32(ti - 1)
                        }
                    }
                }
                O[row + j] = op
                switch op {
                case .mergedSpoken:
                    let isAhead = ti >= position
                    let isContent = !doc.isStopword[ti]
                    P[row + j] = P[from] + 1; K[row + j] = K[from]
                    AP[row + j] = AP[from] + (isAhead ? 1 : 0)
                    AC[row + j] = AC[from] + (isAhead && isContent ? 1 : 0)
                    AE[row + j] = isAhead ? AE[from] : 0
                    KS[row + j] = 0; ES[row + j] = 0
                case .mergedScript:
                    let isAhead = ti >= position
                    P[row + j] = P[from] + 1; K[row + j] = K[from]
                    AP[row + j] = AP[from] + (isAhead ? 1 : 0)
                    AC[row + j] = AC[from] + (isAhead ? 1 : 0)
                    AE[row + j] = isAhead ? AE[from] : 0
                    KS[row + j] = 0; ES[row + j] = 0
                case .start:
                    P[row + j] = 0; K[row + j] = 0
                    AP[row + j] = 0; AC[row + j] = 0; AE[row + j] = 0
                    KS[row + j] = 0; ES[row + j] = 0
                case .match:
                    let isAhead = ti >= position
                    let isContent = !doc.isStopword[ti]
                    P[row + j] = P[prev + j - 1] + (isContent ? 1 : 0); K[row + j] = K[prev + j - 1]
                    AP[row + j] = AP[prev + j - 1] + (isAhead ? 1 : 0)
                    AC[row + j] = AC[prev + j - 1] + (isAhead && isContent ? 1 : 0)
                    AE[row + j] = isAhead ? AE[prev + j - 1] : 0
                    KS[row + j] = 0; ES[row + j] = 0
                case .mismatch:
                    P[row + j] = P[prev + j - 1]; K[row + j] = K[prev + j - 1]
                    AP[row + j] = AP[prev + j - 1]; AC[row + j] = AC[prev + j - 1]
                    AE[row + j] = (lo + j >= position) ? (AE[prev + j - 1] + 1) : AE[prev + j - 1]
                    KS[row + j] = KS[prev + j - 1]; ES[row + j] = ES[prev + j - 1] + 1
                case .extraSpoken:
                    P[row + j] = P[prev + j]; K[row + j] = K[prev + j]
                    AP[row + j] = AP[prev + j]; AC[row + j] = AC[prev + j]
                    AE[row + j] = (lo + j >= position) ? (AE[prev + j] + 1) : AE[prev + j]
                    KS[row + j] = KS[prev + j]; ES[row + j] = ES[prev + j] + 1
                case .skippedScript:
                    P[row + j] = 0
                    K[row + j] = O[row + j - 1] == .skippedScript ? K[row + j - 1] + 1 : 1
                    AP[row + j] = AP[row + j - 1]; AC[row + j] = AC[row + j - 1]
                    AE[row + j] = AE[row + j - 1]
                    KS[row + j] = KS[row + j - 1] + 1; ES[row + j] = ES[row + j - 1]
                }
                H[row + j] = best
                M[row + j] = matches
                C[row + j] = content
                R[row + j] = recent
                S[row + j] = start
            }
        }

        func unexplainedCost(_ k: Int) -> Float {
            let s = spoken[k]
            if s.isCJK {
                return TextNormalizer.stopwords.contains(s.text) ? 0.2 : 0.55
            }
            return TextNormalizer.stopwords.contains(s.text) || s.text.count < 4 ? 0.25 : 0.7
        }
        // When ad-libbing, require the very latest spoken word/char (or at most 1 trailing slip)
        // to be on the script — prevents stale words from several seconds ago triggering a false jump.
        let endings: [(Int, Float)] = adLib
            ? [(0, 0), (1, unexplainedCost(m - 1))]
            : [
                (0, 0),
                (1, unexplainedCost(m - 1)),
                (2, m >= 2 ? unexplainedCost(m - 1) + unexplainedCost(m - 2) : 0),
            ]

        var result: Candidate? = nil
        var singleResult: Candidate? = nil
        for j in 1...L {
            let next = lo + j
            let delta = next - position
            for (rowBack, penalty) in endings where m - rowBack >= 1 {
                let idx = (m - rowBack) * w + j
                guard O[idx].isMatch else { continue }
                let score = H[idx] - penalty
                let matches = Int(M[idx])
                let contentMatches = Int(C[idx])
                let recent = R[idx]
                let st = Int(S[idx])
                let atSentenceStart = st >= 0 && (doc.sentenceStartTokens.contains(st) || doc.sentenceStartTokens.contains(st - 1))

                let recentNeeded: Float
                if adLib && doc.isChinese {
                    recentNeeded = delta > 20 || delta < -2 ? 1.65 : 1.35
                } else if adLib {
                    recentNeeded = 1.15
                } else if doc.isChinese {
                    // Single Chinese stopword ("啊/的/了") weighs 0.40, while a real content char weighs >=0.65.
                    // Requiring >=0.62 prevents a stray filler/particle at the start of an ad-lib from pulling ahead.
                    recentNeeded = delta > 14 || delta < -2 ? 1.15 : (delta <= 3 ? 0.62 : 0.9)
                } else {
                    recentNeeded = delta > 14 || delta < -2 ? 1.0 : (delta <= 3 ? 0.4 : 0.75)
                }

                // Never let a Chinese jump over skipped script characters land solely on stopwords,
                // and never advance past `position` on a single coincidental character after off-script speech
                // or when skipping tokens across a sentence boundary.
                let stopwordOnlySkip = doc.isChinese && delta >= 2 && K[idx] >= 1 && P[idx] == 0
                let remaining = doc.tokens.count - position
                let weakPostPosAdvance = doc.isChinese && delta > 0 && remaining >= 2 && (
                    (AE[idx] >= 1 && (AP[idx] < 2 || AC[idx] < 1))
                    || (delta >= 2 && doc.sentenceStartTokens.contains(position) && (AP[idx] < 2 || AC[idx] < 1))
                )
                // In ad-lib hold mode, forward re-anchor must earn real matches past `position`
                // rather than borrowing leftover score from before the ad-lib started.
                let weakAdLibForward = adLib && doc.isChinese && delta > 0 && remaining >= 3 && (AP[idx] < 3 || AC[idx] < 2)
                let normal = !stopwordOnlySkip && !weakPostPosAdvance && !weakAdLibForward && (delta == 0 || recent >= recentNeeded)
                    && passes(score: score, matches: matches, contentMatches: contentMatches,
                              delta: delta, strict: strict, adLib: adLib, sentenceStart: atSentenceStart, rowBack: rowBack)
                let singleWordJump = !strict && !adLib && matches >= 1 && delta >= 2 && delta <= 12 && recent >= 0.8
                    && isDistinctiveNearPosition(next - 1)
                guard score > 0, normal || singleWordJump else { continue }
                let tentative = !normal || (delta > 3 && K[idx] >= 2 && P[idx] <= 1)
                if tentative && (strict || adLib || rowBack > 0) { continue }
                let adjusted = score
                    - 0.008 * Float(max(0, delta - 6))
                    - 0.02 * Float(max(0, -delta))
                if !tentative {
                    if adjusted > (result?.adjusted ?? -.infinity) {
                        result = Candidate(next: next, score: score, matches: matches, contentMatches: contentMatches,
                                           recent: recent, adjusted: adjusted, rowBack: rowBack, cell: idx)
                    }
                } else if adjusted > (singleResult?.adjusted ?? -.infinity) {
                    singleResult = Candidate(next: next, score: score, matches: matches, contentMatches: contentMatches,
                                             recent: recent, adjusted: adjusted, rowBack: rowBack, single: true, cell: idx)
                }
            }
        }

        func heard(from cell: Int) -> [Int] {
            var out: [Int] = []
            var i = cell / w, j = cell % w
            while i > 0 && j > 0 {
                switch O[i * w + j] {
                case .start: i = 0
                case .match: out.append(lo + j - 1); i -= 1; j -= 1
                case .mismatch: out.append(lo + j - 1); i -= 1; j -= 1
                case .mergedSpoken: out.append(lo + j - 1); i -= 2; j -= 1
                case .mergedScript: out.append(lo + j - 1); out.append(lo + j - 2); i -= 1; j -= 2
                case .extraSpoken: i -= 1
                case .skippedScript: j -= 1
                }
            }
            return out.reversed()
        }
        if let c = result?.cell { result?.heard = heard(from: c) }
        if let c = singleResult?.cell { singleResult?.heard = heard(from: c) }
        return (result, singleResult)
    }

    private func isDistinctiveNearPosition(_ t: Int) -> Bool {
        guard t >= 0, t < doc.tokens.count, doc.weights[t] >= 0.8 else { return false }
        let word = doc.tokens[t]
        guard !TextNormalizer.isCJKToken(word), word.count >= 5 else { return false }
        let lo = max(0, position - 10), hi = min(doc.tokens.count, position + 40)
        var n = 0
        for i in lo..<hi where doc.tokens[i] == word { n += 1 }
        return n == 1
    }

    private func passes(
        score: Float,
        matches: Int,
        contentMatches: Int,
        delta: Int,
        strict: Bool,
        adLib: Bool,
        sentenceStart: Bool,
        rowBack: Int
    ) -> Bool {
        if doc.isChinese {
            return passesChinese(
                score: score,
                matches: matches,
                contentMatches: contentMatches,
                delta: delta,
                strict: strict,
                adLib: adLib,
                sentenceStart: sentenceStart,
                rowBack: rowBack
            )
        }
        if strict {
            return matches >= 4 && contentMatches >= 2 && score >= 2.6
        }
        if adLib {
            if sentenceStart && matches >= 3 && contentMatches >= 2 && score >= 2.0 {
                return true
            }
            return matches >= 4 && contentMatches >= 2 && score >= 2.4
        }
        if sentenceStart && (delta < -2 || delta > 14) && matches >= 3 && score >= 1.8 {
            return true
        }
        switch delta {
        case -2...14:
            return matches >= 2 && score >= 1.05
        case 15...:
            return matches >= 3 && score >= min(3.0, 1.6 + 0.012 * Float(delta - 14))
        case -6 ..< -2:
            return matches >= 3 && score >= 1.9
        default:
            let need = min(3.2, 2.3 + 0.005 * Float(-delta))
            return (matches >= 4 && score >= need) || (matches >= 3 && score >= need + 0.3)
        }
    }

    /// Chinese-specific thresholds tuned so:
    /// 1. Normal consecutive reading (`delta 1...4`) stays instantaneous (2 chars).
    /// 2. Casual 2-char keyword overlap during an ad-lib NEVER prematurely pulls the prompter forward.
    /// 3. Returning to the script (next line, mid-sentence, or skipping 1–3 sentences) snaps back in 4–5 chars.
    private func passesChinese(
        score: Float,
        matches: Int,
        contentMatches: Int,
        delta: Int,
        strict: Bool,
        adLib: Bool,
        sentenceStart: Bool,
        rowBack: Int
    ) -> Bool {
        // Far global re-anchor (beyond +/- local window): require solid multi-char phrase.
        if strict {
            return rowBack == 0 && matches >= 6 && contentMatches >= 4 && score >= 4.2
        }

        // Ad-lib hold mode: stay locked until the speaker clearly speaks the matching script line.
        if adLib {
            if delta >= 0 && delta <= 24 {
                if sentenceStart && rowBack == 0 && matches >= 4 && contentMatches >= 2 && score >= 2.4 {
                    return true
                }
                return matches >= 4 && contentMatches >= 3 && score >= 2.7
            }
            if delta > 24 {
                if sentenceStart && rowBack == 0 && matches >= 4 && contentMatches >= 3 && score >= 2.85 {
                    return true
                }
                return rowBack == 0 && matches >= 5 && contentMatches >= 3 && score >= 3.3
            }
            // Re-reading an earlier sentence after ad-libbing
            return rowBack == 0 && matches >= 5 && contentMatches >= 3 && score >= 3.4
        }

        // Normal following mode:
        if sentenceStart && (delta < -2 || delta > 14) && matches >= 4 && contentMatches >= 2 && score >= 2.35 {
            return true
        }
        switch delta {
        case -2...4:
            // Smooth character-by-character tracking right at the current spot
            return matches >= 2 && score >= 1.05
        case 5...14:
            // Prevent a single stray 2-char keyword from yanking ahead while keeping short skips fast
            return matches >= 3 && contentMatches >= 2 && score >= 1.95
        case 15...:
            // Skipping 1–3 sentences cleanly within 4–5 spoken characters
            let need = min(3.4, 2.35 + 0.008 * Float(delta - 14))
            return matches >= 4 && contentMatches >= 2 && score >= need
        case -8 ..< -2:
            return matches >= 4 && contentMatches >= 2 && score >= 2.3
        default:
            let need = min(3.8, 2.7 + 0.005 * Float(-delta))
            return matches >= 4 && contentMatches >= 3 && score >= need
        }
    }
}

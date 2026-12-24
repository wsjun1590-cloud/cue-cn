import Foundation

/// Talking points are ad-libbed, so we match keywords (both Chinese characters and English words)
/// and highlight the talking point you're currently covering.
final class PointTracker {

    let points: [String]
    private let keywords: [[(text: String, phonetic: String, isCJK: Bool)]]
    private(set) var current = 0
    private var hypBase = 0

    init(points: [String]) {
        self.points = points
        self.keywords = points.map { point in
            var seen = Set<String>()
            let useCN = TextNormalizer.containsCJK(point)
            return TextNormalizer.tokens(point, chineseNumbers: useCN)
                .filter { tok in
                    let cjk = TextNormalizer.isCJKToken(tok)
                    let okLen = cjk || tok.count >= 3
                    return okLen && !TextNormalizer.stopwords.contains(tok) && seen.insert(tok).inserted
                }
                .map { ($0, TextNormalizer.phonetic($0), TextNormalizer.isCJKToken($0)) }
        }
    }

    func set(_ index: Int, hypothesisCount: Int) {
        guard !points.isEmpty else { return }
        current = min(max(0, index), points.count - 1)
        hypBase = hypothesisCount
    }

    func newUtterance() { hypBase = 0 }

    @discardableResult
    func update(hypothesis: [String]) -> Bool {
        guard points.count > 1, hypothesis.count > hypBase else { return false }
        let tail = hypothesis[hypBase...].suffix(16)
        let spoken = tail.map { ($0, TextNormalizer.phonetic($0), TextNormalizer.isCJKToken($0)) }

        var bestIndex = current
        var bestHits = 0
        for (k, kws) in keywords.enumerated() where k != current && !kws.isEmpty {
            var hits = 0
            var longHit = false
            for kw in kws {
                let matched = spoken.contains { s in
                    if s.0 == kw.text { return true }
                    if kw.isCJK && s.2 && !kw.phonetic.isEmpty && s.1 == kw.phonetic { return true }
                    if !kw.isCJK && !s.2 && kw.phonetic.count >= 3 && s.1 == kw.phonetic { return true }
                    return false
                }
                if matched {
                    hits += 1
                    if !kw.isCJK && kw.text.count >= 6 { longHit = true }
                }
            }
            let needed = k == current + 1 ? (kws.count <= 2 && longHit ? 1 : 2) : 3
            if hits >= needed && hits > bestHits {
                bestHits = hits
                bestIndex = k
            }
        }
        guard bestIndex != current else { return false }
        current = bestIndex
        hypBase = hypothesis.count
        return true
    }
}

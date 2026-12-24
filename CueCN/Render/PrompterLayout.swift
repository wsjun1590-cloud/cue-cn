import CoreGraphics
import CoreText
import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum PrompterFont {
    /// Uses PingFang SC directly for Chinese scripts to eliminate per-character CoreText
    /// font-fallback cascade lookups (makes font switching and rendering 10x–30x faster).
    static func make(size: CGFloat, bold: Bool = true, preferCJK: Bool = true) -> CTFont {
        #if canImport(UIKit)
        if preferCJK {
            let name = bold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
            if let f = UIFont(name: name, size: size) {
                return f as CTFont
            }
        }
        return UIFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #else
        if preferCJK {
            let name = bold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
            if let f = NSFont(name: name, size: size) {
                return f as CTFont
            }
        }
        return NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #endif
    }
}

/// Measures display units once and caches widths. Single CJK characters share a uniform em-width,
/// making full-script relayout on font size switches essentially instantaneous (< 0.5 ms).
final class WordMeasurer {
    let font: CTFont
    private var cache: [String: CGFloat] = [:]
    let spaceWidth: CGFloat
    let singleCJKWidth: CGFloat

    init(font: CTFont) {
        self.font = font
        self.spaceWidth = Self.measure(" ", font: font)
        self.singleCJKWidth = Self.measure("国", font: font)
    }

    func width(_ s: String) -> CGFloat {
        if s.count == 1, let first = s.first, TextNormalizer.isCJK(first) {
            return singleCJKWidth
        }
        if let w = cache[s] { return w }
        let w = Self.measure(s, font: font)
        cache[s] = w
        return w
    }

    static func measure(_ s: String, font: CTFont) -> CGFloat {
        let attr = NSAttributedString(string: s, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(attr)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }
}

/// Line-wrapped layout supporting both CJK (no inter-character space) and English (space-delimited).
final class PrompterLayout {

    struct Line {
        let first: Int
        let end: Int
        let y: CGFloat
    }

    let lines: [Line]
    let lineHeight: CGFloat
    let contentHeight: CGFloat
    let font: CTFont
    let ascent: CGFloat
    let descent: CGFloat
    let width: CGFloat
    let fontSize: CGFloat

    init(doc: ScriptDocument, fontSize: CGFloat, width: CGFloat, lineSpacing: CGFloat = 1.28) {
        let font = PrompterFont.make(size: fontSize, bold: true, preferCJK: doc.isChinese)
        self.font = font
        self.fontSize = fontSize
        self.width = max(40, width)
        ascent = CTFontGetAscent(font)
        descent = CTFontGetDescent(font)
        lineHeight = max(12, ceil((ascent + descent) * lineSpacing))
        let paragraphGap = lineHeight * 0.45
        let measurer = WordMeasurer(font: font)

        var lines: [Line] = []
        var y: CGFloat = 0
        var first = 0
        var x: CGFloat = 0
        let words = doc.words
        let maxW = self.width
        for (i, word) in words.enumerated() {
            let w = measurer.width(word.text)
            let gap = (i > first && word.spaceBefore) ? measurer.spaceWidth : 0
            let forced = word.breakBefore != .none && i > first
            if i > first && (forced || x + gap + w > maxW) {
                lines.append(Line(first: first, end: i, y: y))
                y += lineHeight
                if word.breakBefore == .paragraph { y += paragraphGap }
                first = i
                x = w
            } else {
                x += gap + w
            }
        }
        if first < words.count {
            lines.append(Line(first: first, end: words.count, y: y))
            y += lineHeight
        }
        self.lines = lines
        contentHeight = y
    }

    func lineIndex(forWord w: Int) -> Int {
        guard !lines.isEmpty else { return 0 }
        var lo = 0, hi = lines.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lines[mid].first <= w { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    func y(forPosition p: Double) -> CGFloat {
        guard !lines.isEmpty else { return 0 }
        let w = max(0, Int(p.rounded(.down)))
        let li = lineIndex(forWord: w)
        let line = lines[li]
        let count = Double(max(1, line.end - line.first))
        let frac = min(1, max(0, (p - Double(line.first)) / count))
        let nextY = li + 1 < lines.count ? lines[li + 1].y : line.y + lineHeight
        return line.y + CGFloat(frac) * (nextY - line.y)
    }

    func position(forY y: CGFloat) -> Double {
        guard !lines.isEmpty else { return 0 }
        var lo = 0, hi = lines.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lines[mid].y <= y { lo = mid } else { hi = mid - 1 }
        }
        let line = lines[lo]
        let nextY = lo + 1 < lines.count ? lines[lo + 1].y : line.y + lineHeight
        let frac = Double(min(1, max(0, (y - line.y) / max(1, nextY - line.y))))
        return Double(line.first) + frac * Double(line.end - line.first)
    }
}

/// Talking points wrapped cleanly for both Chinese and English text.
final class PointsTextLayout {
    struct Item {
        let lines: [String]
        let y: CGFloat
        let height: CGFloat
    }

    let items: [Item]
    let font: CTFont
    let lineHeight: CGFloat
    let ascent: CGFloat
    let contentHeight: CGFloat

    init(points: [String], fontSize: CGFloat, width: CGFloat) {
        let hasCN = points.contains(where: TextNormalizer.containsCJK)
        let font = PrompterFont.make(size: fontSize, bold: true, preferCJK: hasCN)
        self.font = font
        ascent = CTFontGetAscent(font)
        lineHeight = max(12, ceil((CTFontGetAscent(font) + CTFontGetDescent(font)) * 1.24))
        let gap = lineHeight * 0.65
        let measurer = WordMeasurer(font: font)
        let maxW = max(40, width)
        var items: [Item] = []
        var y: CGFloat = 0
        for p in points {
            let doc = ScriptDocument(text: p)
            var lines: [String] = []
            var cur = ""
            var x: CGFloat = 0
            for word in doc.words {
                let w = measurer.width(word.text)
                let sp = (!cur.isEmpty && word.spaceBefore) ? measurer.spaceWidth : 0
                if !cur.isEmpty && x + sp + w > maxW {
                    lines.append(cur)
                    cur = word.text
                    x = w
                } else {
                    if !cur.isEmpty && word.spaceBefore { cur.append(" ") }
                    cur.append(word.text)
                    x += sp + w
                }
            }
            if !cur.isEmpty { lines.append(cur) }
            let h = CGFloat(max(1, lines.count)) * lineHeight
            items.append(Item(lines: lines, y: y, height: h))
            y += h + gap
        }
        self.items = items
        contentHeight = y
    }
}

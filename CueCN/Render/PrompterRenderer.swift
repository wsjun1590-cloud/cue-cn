import CoreGraphics
import CoreText
import Foundation

struct PrompterFrame {
    enum Indicator: Equatable {
        case listening(Float)
        case adLib
        case paused
        case tilt
        case auto
        case problem
    }

    var size: CGSize
    var scriptSize: CGSize
    var pinnedRect: CGRect
    var backgroundAlpha: CGFloat = 1.0
    var doc: ScriptDocument
    var layout: PrompterLayout
    var padX: CGFloat
    var scriptTop: CGFloat
    var scrollY: CGFloat
    var spoken: SpokenMarks
    var now: Double
    var dimSpoken: Bool
    var readingLineY: CGFloat

    var pointsLayout: PointsTextLayout?
    var pointsScroll: CGFloat
    var pinnedPoints: [String]
    var pinnedFontSize: CGFloat
    var currentPoint: Int

    var indicator: Indicator
    var showCornerIndicator: Bool = true
    var progress: Double
    var toast: String?
    var toastAlpha: CGFloat
}

enum PrompterRenderer {

    static let background = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    static let accent = CGColor(red: 1, green: 0.78, blue: 0.16, alpha: 1)
    static let green = CGColor(red: 0.19, green: 0.82, blue: 0.35, alpha: 1)
    static let cyan = CGColor(red: 0.25, green: 0.78, blue: 0.96, alpha: 1)
    static let orange = CGColor(red: 1, green: 0.58, blue: 0.0, alpha: 1)
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private static let topFadeGradient: CGGradient? = CGGradient(
        colorsSpace: colorSpace,
        colors: [background, CGColor(red: 0, green: 0, blue: 0, alpha: 0)] as CFArray,
        locations: [0, 1]
    )

    static func white(_ a: CGFloat) -> CGColor { CGColor(red: 1, green: 1, blue: 1, alpha: a) }

    static func draw(_ f: PrompterFrame, in ctx: CGContext) {
        let W = f.size.width, H = f.size.height
        ctx.saveGState()
        if f.backgroundAlpha < 0.99 {
            ctx.clear(CGRect(x: 0, y: 0, width: W, height: H))
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: f.backgroundAlpha))
            ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        } else {
            ctx.setFillColor(background)
            ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        }
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)

        if let pl = f.pointsLayout {
            drawPointsOnly(f, pl, ctx)
        } else {
            drawScript(f, ctx)
            if !f.pinnedPoints.isEmpty { drawPinned(f, ctx) }
        }

        drawChrome(f, ctx)
        ctx.restoreGState()
    }

    private static func drawScript(_ f: PrompterFrame, _ ctx: CGContext) {
        let L = f.layout
        let W = f.scriptSize.width, H = f.scriptSize.height
        let areaTop = f.scriptTop
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: areaTop, width: W, height: H - areaTop))

        let dimBy: CGFloat = f.dimSpoken ? 0.76 : 0
        let upcoming = white(1)
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

        let topY = f.scrollY - L.lineHeight
        let bottomY = f.scrollY + (H - areaTop) + L.lineHeight
        var li = max(0, L.lineIndex(forWord: Int(L.position(forY: max(0, topY)))))
        let baselineOffset = (L.lineHeight - (L.ascent + L.descent)) / 2 + L.ascent
        while li < L.lines.count {
            let line = L.lines[li]
            if line.y > bottomY { break }
            let screenY = areaTop + (line.y - f.scrollY)
            // Run-length batch consecutive words with the same quantized opacity into 1-2 spans
            // instead of allocating 20+ tiny NSAttributedStrings per Chinese line.
            let text = NSMutableAttributedString()
            var runStr = ""
            var runBucket = -1
            func flushRun() {
                guard !runStr.isEmpty else { return }
                let alpha = runBucket <= 0 ? CGFloat(1) : (1 - dimBy * CGFloat(runBucket) / 20.0)
                let color = runBucket <= 0 ? upcoming : white(alpha)
                text.append(NSAttributedString(string: runStr, attributes: [fontKey: L.font, colorKey: color]))
                runStr.removeAll(keepingCapacity: true)
            }
            for w in line.first..<line.end {
                let word = f.doc.words[w]
                let a = dimBy > 0 ? f.spoken.amount(w, now: f.now) : 0
                let bucket = a <= 0.01 ? 0 : (a >= 0.99 ? 20 : Int((a * 20).rounded()))
                if bucket != runBucket {
                    flushRun()
                    runBucket = bucket
                }
                if w > line.first && word.spaceBefore {
                    runStr.append(" ")
                }
                runStr.append(word.text)
            }
            flushRun()
            let ctLine = CTLineCreateWithAttributedString(text)
            ctx.textPosition = CGPoint(x: f.padX, y: screenY + baselineOffset)
            CTLineDraw(ctLine, ctx)
            li += 1
        }

        if f.backgroundAlpha >= 0.99 {
            let fadeEnd = f.readingLineY - L.lineHeight * PrompterEngine.readingBand / 2 - 2
            fadeTop(ctx, from: areaTop, to: max(areaTop + 1, fadeEnd), width: W)
        }

        // Subtle gold eye-anchor bar on the left edge of the active reading line.
        let barH = L.lineHeight * 0.62
        let barY = max(areaTop + 2, f.readingLineY + (L.lineHeight - barH) / 2)
        let barRect = CGRect(x: 4, y: barY, width: 3, height: barH)
        ctx.setFillColor(accent)
        ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func fadeTop(_ ctx: CGContext, from y0: CGFloat, to y1: CGFloat, width: CGFloat) {
        guard let g = topFadeGradient else { return }
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: y0, width: width, height: y1 - y0))
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: y0), end: CGPoint(x: 0, y: y1), options: [])
        ctx.restoreGState()
    }

    private static func drawPinned(_ f: PrompterFrame, _ ctx: CGContext) {
        let r = f.pinnedRect
        guard r.width > 0, r.height > 0 else { return }
        let size = f.pinnedFontSize
        let font = PrompterFont.make(size: size)
        let rowH = ceil(size * 1.45)
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let ascent = CTFontGetAscent(font)
        let dashW = size * 1.2
        let left = f.padX
        let maxW = Double(r.maxX - f.padX - 18 - left - dashW)
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [fontKey: font, colorKey: white(0.5)]))

        ctx.setFillColor(white(0.16))
        ctx.fill(CGRect(x: f.padX, y: r.minY + 2, width: f.size.width - f.padX * 2, height: 1))

        for (k, idx) in pinnedRows(count: f.pinnedPoints.count, current: f.currentPoint).enumerated() {
            let y = r.minY + 10 + CGFloat(k) * rowH
            let isCurrent = idx == f.currentPoint
            let dash = NSAttributedString(string: "–", attributes: [fontKey: font, colorKey: isCurrent ? accent : white(0.35)])
            ctx.textPosition = CGPoint(x: left, y: y + ascent)
            CTLineDraw(CTLineCreateWithAttributedString(dash), ctx)
            let text = NSAttributedString(string: f.pinnedPoints[idx],
                                          attributes: [fontKey: font, colorKey: isCurrent ? white(1) : white(0.5)])
            let line = CTLineCreateWithAttributedString(text)
            ctx.textPosition = CGPoint(x: left + dashW, y: y + ascent)
            CTLineDraw(CTLineCreateTruncatedLine(line, maxW, .end, ellipsis) ?? line, ctx)
        }
    }

    static func pinnedRows(count: Int, current: Int) -> [Int] {
        guard count > 0 else { return [] }
        if count <= 2 { return Array(0..<count) }
        let start = min(max(0, current), count - 2)
        return [start, start + 1]
    }

    static func pinnedHeight(count: Int, fontSize: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        return 10 + CGFloat(min(2, count)) * ceil(fontSize * 1.45) + 6
    }

    private static func drawPointsOnly(_ f: PrompterFrame, _ pl: PointsTextLayout, _ ctx: CGContext) {
        let H = f.size.height
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let indent = pl.lineHeight * 0.9
        let topPad: CGFloat = 18

        for (k, item) in pl.items.enumerated() {
            let y = topPad + item.y - f.pointsScroll
            if y + item.height < 0 || y > H { continue }
            let isCurrent = k == f.currentPoint
            let dash = NSAttributedString(string: "–", attributes: [fontKey: pl.font, colorKey: isCurrent ? accent : white(0.3)])
            ctx.textPosition = CGPoint(x: f.padX, y: y + pl.ascent)
            CTLineDraw(CTLineCreateWithAttributedString(dash), ctx)
            for (i, text) in item.lines.enumerated() {
                let a = NSAttributedString(string: text, attributes: [fontKey: pl.font, colorKey: isCurrent ? white(1) : white(0.42)])
                ctx.textPosition = CGPoint(x: f.padX + indent, y: y + CGFloat(i) * pl.lineHeight + pl.ascent)
                CTLineDraw(CTLineCreateWithAttributedString(a), ctx)
            }
        }
    }

    private static func drawChrome(_ f: PrompterFrame, _ ctx: CGContext) {
        let W = f.size.width, H = f.size.height

        if f.progress > 0 {
            ctx.setFillColor(white(0.1))
            ctx.fill(CGRect(x: 0, y: H - 3, width: W, height: 3))
            ctx.setFillColor(accent)
            ctx.fill(CGRect(x: 0, y: H - 3, width: W * CGFloat(min(1, f.progress)), height: 3))
        }

        if f.showCornerIndicator {
            let center = CGPoint(x: W - 18, y: H - 18)
            let r: CGFloat = 4.5
            var color: CGColor
            switch f.indicator {
            case .listening(let level):
                let on = min(1, max(0, CGFloat(level)))
                color = CGColor(red: 0.42 - 0.23 * on, green: 0.42 + 0.40 * on, blue: 0.42 - 0.07 * on, alpha: 0.9)
            case .adLib: color = cyan
            case .paused: color = white(0.45)
            case .tilt, .auto: color = accent
            case .problem: color = orange
            }
            ctx.setFillColor(color)
            if f.indicator == .paused {
                ctx.fill(CGRect(x: center.x - 4.5, y: center.y - 5, width: 3, height: 10))
                ctx.fill(CGRect(x: center.x + 1.5, y: center.y - 5, width: 3, height: 10))
            } else {
                ctx.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            }
        }

        if let toast = f.toast, f.toastAlpha > 0.01 {
            let font = PrompterFont.make(size: 15)
            let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
            let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: toast, attributes: [fontKey: font, colorKey: white(f.toastAlpha)]))
            let tw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let pill = CGRect(x: (W - tw) / 2 - 14, y: H - 46, width: tw + 28, height: 30)
            ctx.setFillColor(CGColor(red: 0.18, green: 0.18, blue: 0.2, alpha: 0.95 * f.toastAlpha))
            ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 15, cornerHeight: 15, transform: nil))
            ctx.fillPath()
            ctx.textPosition = CGPoint(x: pill.minX + 14, y: pill.midY + CTFontGetAscent(font) / 2 - 2)
            CTLineDraw(line, ctx)
        }
    }
}

import CoreText
import UIKit

/// 页面几何：整页大小、正文区、页眉区、页脚区（都在页面坐标里）。
struct EPUBPageGeometry: Equatable {
    var size: CGSize
    var contentRect: CGRect
    var headerRect: CGRect
    var footerRect: CGRect
}

/// 页眉页脚组件设置（和文字阅读页同一套：组件布局或「页眉左 / 中 / 右」经典位置，都换算成组件）。
struct EPUBTipConfiguration: Equatable {
    /// 章节首页 / 正文页的组件。
    var firstPage: [ReaderTipComponent] = []
    var body: [ReaderTipComponent] = []
    var headerLine = false
    var footerLine = false
    var font: UIFont = .systemFont(ofSize: 12)
}

/// 页面外观：背景、文字颜色、背景图、页眉页脚开关。
struct EPUBPageAppearance {
    var background: UIColor
    var text: UIColor
    var backgroundImage: UIImage?
    var showsHeader: Bool
    var showsFooter: Bool
    /// 页眉页脚组件。
    var tips = EPUBTipConfiguration()
    /// 文字底线：0 关闭、1 实线、2 虚线（阅读设置「显示 › 文字处理 › 文字底线」）。
    var underlineMode = 0
    /// 打开这本书的时间（「阅读时长」组件）。
    var openedAt = Date()
}

/// 页眉页脚上的文字和数值。
struct EPUBPageChrome: Equatable {
    var title: String
    var pageText: String
    var percent: String
    var bookName = ""
    /// 本章第几页（从 1 开始）/ 共几页；0 表示不显示页码（上下滚动模式）。
    var page = 0
    var totalPages = 0
    var chapterNumber = 0
    var chapterCount = 0
    var chapterFraction: Double = 0
    var totalFraction: Double = 0
    /// 章节首页（用「首页」那套组件）。
    var isFirstPage = false
}

/// 正则高亮在 EPUB 页面上的一处命中（本 spine 的字符范围）：文字颜色、自绘底色、下划线 / 删除线。
struct EPUBDecorationSpan {
    var range: NSRange
    var color: UIColor?
    var drawing: ReaderHighlightDrawing?
    var underline: UIColor?
    var strike: UIColor?
    var dashed = false
}

/// 一整页（背景 + 页眉 + 正文 + 页脚）画在同一个视图里，翻页时整页一起动，页眉页脚不会单独闪。
final class EPUBPageView: UIView {
    enum Part { case full, contentOnly, chromeOnly }

    var layout: EPUBChapterLayout?
    var pageIndex = 0
    var geometry: EPUBPageGeometry
    var appearance: EPUBPageAppearance
    var chrome: EPUBPageChrome
    var part: Part
    let publication: EPUBPublication?
    /// 朗读中的句段（本章字符范围）：画浅色底，跟读时看得出读到哪里。
    var highlight: NSRange?
    var highlightColor: UIColor = UIColor.systemYellow.withAlphaComponent(0.28)
    /// 正则高亮（阅读设置「正则高亮」）在本 spine 里的命中，按位置排好。
    var decorations: [EPUBDecorationSpan] = []

    init(publication: EPUBPublication?, geometry: EPUBPageGeometry, appearance: EPUBPageAppearance,
         chrome: EPUBPageChrome, part: Part = .full) {
        self.publication = publication
        self.geometry = geometry
        self.appearance = appearance
        self.chrome = chrome
        self.part = part
        super.init(frame: CGRect(origin: .zero, size: geometry.size))
        isOpaque = part != .contentOnly
        backgroundColor = part == .contentOnly ? .clear : appearance.background
        contentMode = .redraw
        clipsToBounds = true
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var page: EPUBPage? {
        guard let layout, layout.pages.indices.contains(pageIndex) else { return nil }
        return layout.pages[pageIndex]
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        if part != .contentOnly { drawBackground(context) }
        if part == .chromeOnly {
            drawChrome()
            return
        }
        guard let page else {
            if part == .full { drawChrome() }
            return
        }
        if let image = page.fullPageImage {
            drawFullPageImage(image, context: context)
            return
        }
        if part == .full { drawChrome() }
        let origin = part == .contentOnly ? CGPoint(x: geometry.contentRect.minX, y: 0) : geometry.contentRect.origin
        if let frame = page.frame {
            drawFrame(frame, at: origin, height: geometry.contentRect.height, context: context)
        } else if !page.lines.isEmpty {
            drawLines(page.lines, at: origin, height: geometry.contentRect.height, context: context)
        }
    }

    private func drawBackground(_ context: CGContext) {
        context.setFillColor(appearance.background.cgColor)
        context.fill(bounds)
        if let image = appearance.backgroundImage, image.size.width > 0, image.size.height > 0 {
            let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                  width: size.width, height: size.height))
        }
    }

    /// 页眉页脚：和文字阅读页同一套组件与摆放规则（ReaderTipBandLayout），组件之间互不重叠，长标题截短。
    private func drawChrome() {
        let color = appearance.text
        let config = appearance.tips
        let components = chrome.isFirstPage ? config.firstPage : config.body
        guard !components.isEmpty else { return }
        let level = UIDevice.current.batteryLevel
        let values = ReaderTipValues(
            bookName: chrome.bookName, chapterTitle: chrome.title,
            page: max(chrome.page, 1), totalPages: max(chrome.totalPages, 1),
            chapterNumber: chrome.chapterNumber, chapterCount: max(chrome.chapterCount, 1),
            chapterFraction: chrome.chapterFraction, totalFraction: chrome.totalFraction,
            date: Date(), battery: level >= 0 ? Int((level * 100).rounded()) : 100,
            readingSeconds: max(Int(Date().timeIntervalSince(appearance.openedAt)), 0)
        )
        // 上下滚动模式没有页码：去掉只和页码有关的组件。
        let visible = components.filter { chrome.page > 0 || !($0.kind == .chapterProgressText || $0.kind == .remainingTime) }
        if appearance.showsHeader {
            drawBand(visible.filter { $0.band == 0 && $0.y == nil }, in: geometry.headerRect, values: values, color: color, font: config.font)
            if config.headerLine { drawDivider(at: geometry.headerRect.maxY, rect: geometry.headerRect, color: color) }
        }
        if appearance.showsFooter {
            drawBand(visible.filter { $0.band == 1 && $0.y == nil }, in: geometry.footerRect, values: values, color: color, font: config.font)
            if config.footerLine { drawDivider(at: geometry.footerRect.maxY, rect: geometry.footerRect, color: color) }
        }
        // 自由摆放的组件：按在整页里的位置画。
        for component in visible where component.y != nil {
            let width = ReaderTipBandLayout.naturalWidth(component, values: values, font: config.font)
            let height = ceil(config.font.lineHeight)
            let center = CGPoint(x: CGFloat(component.x) * bounds.width, y: CGFloat(component.y ?? 0) * bounds.height)
            let x = min(max(center.x - width / 2, 2), max(bounds.width - width - 2, 2))
            let y = min(max(center.y - height / 2, 0), max(bounds.height - height, 0))
            drawComponent(component, in: CGRect(x: x, y: y, width: width, height: height), values: values, color: color, font: config.font)
        }
    }

    private func drawDivider(at y: CGFloat, rect: CGRect, color: UIColor) {
        color.withAlphaComponent(0.35).setFill()
        UIRectFill(CGRect(x: rect.minX, y: y - 0.5, width: rect.width, height: 0.5))
    }

    private func drawBand(_ components: [ReaderTipComponent], in rect: CGRect, values: ReaderTipValues, color: UIColor, font: UIFont) {
        guard !components.isEmpty, rect.width > 1 else { return }
        for item in ReaderTipBandLayout.place(components, values: values, font: font, total: rect.width) where item.width > 0.5 {
            drawComponent(item.component, in: CGRect(x: rect.minX + item.leading, y: rect.minY, width: item.width, height: rect.height),
                          values: values, color: color, font: font)
        }
    }

    private func drawComponent(_ component: ReaderTipComponent, in rect: CGRect, values: ReaderTipValues, color: UIColor, font: UIFont) {
        switch component.kind {
        case .progressBar:
            drawBar(fraction: values.totalFraction, in: CGRect(x: rect.minX, y: rect.midY - 1.5, width: min(64, rect.width), height: 3), color: color)
        case .batteryBar:
            drawBar(fraction: Double(values.battery) / 100, in: CGRect(x: rect.minX, y: rect.midY - 2, width: min(36, rect.width), height: 4), color: color)
        case .batteryIcon, .batteryIconNumber:
            drawBattery(in: CGRect(x: rect.minX, y: rect.midY - 5.5, width: 22, height: 11), color: color.withAlphaComponent(0.75),
                        number: component.kind == .batteryIconNumber ? values.battery : nil)
        default:
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let height = ceil(font.lineHeight)
            let textRect = CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
            (values.text(component) as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                                      attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style], context: nil)
        }
    }

    private func drawBar(fraction: Double, in rect: CGRect, color: UIColor) {
        color.withAlphaComponent(0.22).setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 2).fill()
        color.withAlphaComponent(0.8).setFill()
        let filled = CGRect(x: rect.minX, y: rect.minY, width: rect.width * CGFloat(min(max(fraction, 0), 1)), height: rect.height)
        UIBezierPath(roundedRect: filled, cornerRadius: rect.height / 2).fill()
    }

    private func drawBattery(in rect: CGRect, color: UIColor, number: Int? = nil) {
        let level = UIDevice.current.batteryLevel
        let body = UIBezierPath(roundedRect: rect, cornerRadius: 2.5)
        color.setStroke()
        body.lineWidth = 1
        body.stroke()
        let cap = UIBezierPath(roundedRect: CGRect(x: rect.maxX + 0.5, y: rect.midY - 2, width: 1.6, height: 4), cornerRadius: 0.8)
        color.setFill()
        cap.fill()
        let fraction = level < 0 ? 1 : CGFloat(level)
        let inner = rect.insetBy(dx: 1.8, dy: 1.8)
        if number != nil { color.withAlphaComponent(0.33).setFill() }
        UIBezierPath(roundedRect: CGRect(x: inner.minX, y: inner.minY, width: max(inner.width * fraction, 0.5), height: inner.height),
                     cornerRadius: 1.2).fill()
        if let number {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let font = UIFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .semibold)
            ("\(number)" as NSString).draw(in: CGRect(x: rect.minX, y: rect.midY - font.lineHeight / 2, width: rect.width, height: font.lineHeight),
                                           withAttributes: [.font: font, .foregroundColor: color.withAlphaComponent(1), .paragraphStyle: style])
        }
    }

    /// 整页图片：封面 / 插图页按整个屏幕等比完整显示（不裁切、不压扁）；
    /// 卷首背景图（background-size: cover）等比铺满整个屏幕，多出的部分居中裁掉。
    private func drawFullPageImage(_ run: EPUBImageRun, context: CGContext) {
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let maxPixel = Int(max(bounds.width, bounds.height) * scale * (run.fill ? 1.25 : 1))
        guard let image = publication?.image(at: run.path, maxPixel: max(maxPixel, 64)) else { return }
        let size = CGSize(width: image.width, height: image.height)
        guard size.width > 0, size.height > 0 else { return }
        let factor = run.fill ? max(bounds.width / size.width, bounds.height / size.height)
                              : min(bounds.width / size.width, bounds.height / size.height)
        let target = CGRect(x: (bounds.width - size.width * factor) / 2, y: (bounds.height - size.height * factor) / 2,
                            width: size.width * factor, height: size.height * factor)
        context.saveGState()
        context.clip(to: bounds)
        context.interpolationQuality = .high
        UIImage(cgImage: image).draw(in: target)
        context.restoreGState()
    }

    /// 横排：逐行逐段（CTRun）绘制。
    /// 每段文字之前都把填充色重设为主题文字颜色——CoreText 画带颜色的段（红色标题、绿色强调）时会把
    /// 上下文的填充色改掉且不恢复，之后「使用上下文颜色」的正文就跟着变红（章首页整页红字的原因）。
    private func drawLines(_ lines: [EPUBLaidLine], at origin: CGPoint, height: CGFloat, context: CGContext) {
        // 本页涉及的正则高亮（按位置排好，只取和本页相交的）。
        var spans: [EPUBDecorationSpan] = []
        if !decorations.isEmpty, let first = lines.first, let last = lines.last {
            let pageRange = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
            spans = decorations.filter { NSIntersectionRange($0.range, pageRange).length > 0 }
        }
        if !spans.isEmpty { drawDecorationBackgrounds(spans, lines: lines, origin: origin, context: context) }
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y + height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        let themeColor = appearance.text.cgColor
        if let highlight, highlight.length > 0 {
            context.setFillColor(highlightColor.cgColor)
            for item in lines {
                let intersection = NSIntersectionRange(item.range, highlight)
                guard intersection.length > 0 else { continue }
                let start = CTLineGetOffsetForStringIndex(item.line, intersection.location, nil)
                var end = CTLineGetOffsetForStringIndex(item.line, NSMaxRange(intersection), nil)
                if NSMaxRange(intersection) >= NSMaxRange(item.range) { end = max(end, item.width - CGFloat(CTLineGetTrailingWhitespaceWidth(item.line))) }
                let y = height - item.baseline - item.descent
                context.fill(CGRect(x: item.x + start - 1, y: y - 1, width: max(end - start, 2) + 2, height: item.ascent + item.descent + 2))
            }
        }
        let rubyKey = kCTRubyAnnotationAttributeName as String
        let underlineKey = kCTUnderlineStyleAttributeName as String
        let colorKey = kCTForegroundColorAttributeName as String
        for item in lines {
            let baselineY = height - item.baseline
            guard let runs = CTLineGetGlyphRuns(item.line) as? [CTRun] else { continue }
            let hasRuby = runs.contains { (CTRunGetAttributes($0) as NSDictionary)[rubyKey] != nil }
            if hasRuby {
                // 注音由 CTLineDraw 一起画（CTRunDraw 不画注音）。
                context.setFillColor(themeColor)
                context.textPosition = CGPoint(x: item.x, y: baselineY)
                CTLineDraw(item.line, context)
                continue
            }
            for run in runs {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                if attributes[EPUBAttribute.image.rawValue] != nil { continue }
                let stringRange = CTRunGetStringRange(run)
                let runX0 = CTLineGetOffsetForStringIndex(item.line, stringRange.location, nil)
                let runX1 = CTLineGetOffsetForStringIndex(item.line, stringRange.location + stringRange.length, nil)
                if let background = attributes[EPUBAttribute.background.rawValue] {
                    // 书里给行内文字的底色（CSS background-color）。
                    context.setFillColor(background as! CGColor)
                    context.fill(CGRect(x: item.x + runX0, y: baselineY - item.descent, width: max(runX1 - runX0, 0), height: item.ascent + item.descent))
                }
                context.setFillColor(themeColor)
                context.setStrokeColor(themeColor)
                context.textPosition = CGPoint(x: item.x, y: baselineY)
                if spans.contains(where: { $0.color != nil }), attributes[colorKey] == nil {
                    drawRun(run, coloredBy: spans, themeColor: themeColor, context: context)
                } else {
                    CTRunDraw(run, context, CFRange(location: 0, length: 0))
                }
                if let style = attributes[underlineKey] as? NSNumber, style.intValue != 0 {
                    // CTRunDraw 不画下划线：自己画。
                    let range = CTRunGetStringRange(run)
                    let x0 = CTLineGetOffsetForStringIndex(item.line, range.location, nil)
                    let x1 = CTLineGetOffsetForStringIndex(item.line, range.location + range.length, nil)
                    let runColor = attributes[colorKey].map { $0 as! CGColor } ?? themeColor
                    context.setFillColor(runColor)
                    context.fill(CGRect(x: item.x + x0, y: baselineY - max(item.descent * 0.55, 1.5), width: max(x1 - x0, 0), height: 0.8))
                }
                if attributes[EPUBAttribute.strike.rawValue] != nil {
                    // CSS text-decoration: line-through（CTRunDraw 不画删除线）。
                    let runColor = attributes[colorKey].map { $0 as! CGColor } ?? themeColor
                    context.setFillColor(runColor)
                    context.fill(CGRect(x: item.x + runX0, y: baselineY + item.ascent * 0.32, width: max(runX1 - runX0, 0), height: 0.8))
                }
            }
        }
        drawLineDecorations(spans, lines: lines, height: height, themeColor: appearance.text, context: context)
        context.setFillColor(themeColor)
        drawImages(Self.imageRuns(lines: lines, height: height), context: context)
        context.restoreGState()
    }

    /// 一个 CTRun 里落在高亮范围内的字用高亮颜色画，其余用主题色（按字形分段画）。
    private func drawRun(_ run: CTRun, coloredBy spans: [EPUBDecorationSpan], themeColor: CGColor, context: CGContext) {
        let count = CTRunGetGlyphCount(run)
        guard count > 0 else { return }
        let runRange = CTRunGetStringRange(run)
        let nsRunRange = NSRange(location: runRange.location, length: runRange.length)
        let relevant = spans.filter { $0.color != nil && NSIntersectionRange($0.range, nsRunRange).length > 0 }
        guard !relevant.isEmpty else {
            CTRunDraw(run, context, CFRange(location: 0, length: 0))
            return
        }
        var indices = [CFIndex](repeating: 0, count: count)
        CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
        let colors = relevant.map { $0.color?.cgColor ?? themeColor }
        func spanIndex(at index: CFIndex) -> Int {
            relevant.lastIndex(where: { NSLocationInRange(index, $0.range) }) ?? -1
        }
        var start = 0
        var current = spanIndex(at: indices[0])
        for glyph in 1...count {
            let next = glyph < count ? spanIndex(at: indices[glyph]) : -2
            if glyph == count || next != current {
                context.setFillColor(current >= 0 ? colors[current] : themeColor)
                CTRunDraw(run, context, CFRange(location: start, length: glyph - start))
                start = glyph
                current = next
            }
        }
    }

    /// 正则高亮的底色 / 背景图（UIKit 坐标，在文字之前画）。
    private func drawDecorationBackgrounds(_ spans: [EPUBDecorationSpan], lines: [EPUBLaidLine], origin: CGPoint, context: CGContext) {
        for span in spans {
            guard let drawing = span.drawing, drawing.drawsBackground else { continue }
            for item in lines {
                let part = NSIntersectionRange(item.range, span.range)
                guard part.length > 0, let box = Self.box(of: part, in: item) else { continue }
                drawing.drawBackground(in: box.offsetBy(dx: origin.x, dy: origin.y), context: context)
            }
        }
    }

    /// 一行里一段文字的范围（行内 UIKit 坐标：x 从正文区左边量，y 从正文区顶部量）。
    private static func box(of part: NSRange, in item: EPUBLaidLine) -> CGRect? {
        let start = CTLineGetOffsetForStringIndex(item.line, part.location, nil)
        var end = CTLineGetOffsetForStringIndex(item.line, NSMaxRange(part), nil)
        if NSMaxRange(part) >= NSMaxRange(item.range) { end = max(end, item.width - CGFloat(CTLineGetTrailingWhitespaceWidth(item.line))) }
        guard end - start > 0.5 else { return nil }
        return CGRect(x: item.x + start, y: item.baseline - item.ascent, width: end - start, height: item.ascent + item.descent)
    }

    /// 文字底线（设置里的「文字底线」）和正则高亮的下划线 / 删除线（CoreText 坐标）。
    private func drawLineDecorations(_ spans: [EPUBDecorationSpan], lines: [EPUBLaidLine], height: CGFloat, themeColor: UIColor, context: CGContext) {
        func stroke(from x0: CGFloat, to x1: CGFloat, y: CGFloat, color: UIColor, dashed: Bool) {
            guard x1 - x0 > 0.5 else { return }
            context.setFillColor(color.cgColor)
            if dashed {
                var x = x0
                while x < x1 {
                    context.fill(CGRect(x: x, y: y, width: min(3, x1 - x), height: 0.8))
                    x += 5
                }
            } else {
                context.fill(CGRect(x: x0, y: y, width: x1 - x0, height: 0.8))
            }
        }
        if appearance.underlineMode != 0 {
            for item in lines where item.range.length > 0 && item.width > 1 {
                let baselineY = height - item.baseline
                let end = item.width - CGFloat(CTLineGetTrailingWhitespaceWidth(item.line))
                stroke(from: item.x, to: item.x + end, y: baselineY - max(item.descent * 0.7, 2),
                       color: themeColor.withAlphaComponent(0.45), dashed: appearance.underlineMode == 2)
            }
        }
        for span in spans where span.underline != nil || span.strike != nil {
            for item in lines {
                let part = NSIntersectionRange(item.range, span.range)
                guard part.length > 0, let box = Self.box(of: part, in: item) else { continue }
                let baselineY = height - item.baseline
                if let color = span.underline {
                    stroke(from: box.minX, to: box.maxX, y: baselineY - max(item.descent * 0.55, 1.5), color: color, dashed: span.dashed)
                }
                if let color = span.strike {
                    stroke(from: box.minX, to: box.maxX, y: baselineY + item.ascent * 0.32, color: color, dashed: span.dashed)
                }
            }
        }
    }

    private func drawFrame(_ frame: CTFrame, at origin: CGPoint, height: CGFloat, context: CGContext) {
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y + height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.setFillColor(appearance.text.cgColor)
        context.setStrokeColor(appearance.text.cgColor)
        CTFrameDraw(frame, context)
        drawImages(Self.imageRuns(in: frame), context: context)
        context.restoreGState()
    }

    private func drawImages(_ items: [(EPUBImageRun, CGRect)], context: CGContext) {
        let scale = window?.screen.scale ?? UIScreen.main.scale
        for (run, rect) in items where !run.fullPage {
            let maxPixel = Int(max(rect.width, rect.height) * scale)
            guard let image = publication?.image(at: run.path, maxPixel: max(maxPixel, 32)) else { continue }
            // CoreText 坐标（y 向上）里直接画 CGImage 正好是正的。
            context.interpolationQuality = .high
            context.draw(image, in: rect)
        }
    }

    /// 横排页里的图片和它们在 CoreText 坐标（y 向上，原点在正文区左下角）里的位置。
    static func imageRuns(lines: [EPUBLaidLine], height: CGFloat) -> [(EPUBImageRun, CGRect)] {
        var result: [(EPUBImageRun, CGRect)] = []
        let key = EPUBAttribute.image.rawValue
        for item in lines {
            guard let runs = CTLineGetGlyphRuns(item.line) as? [CTRun] else { continue }
            for run in runs {
                guard let image = (CTRunGetAttributes(run) as NSDictionary)[key] as? EPUBImageRun else { continue }
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), &ascent, &descent, nil))
                let x = CTLineGetOffsetForStringIndex(item.line, CTRunGetStringRange(run).location, nil)
                let baselineY = height - item.baseline
                result.append((image, CGRect(x: item.x + x, y: baselineY - descent, width: width, height: ascent + descent)))
            }
        }
        return result
    }

    /// 竖排页里的图片和它们在 CoreText 坐标里的位置。
    static func imageRuns(in frame: CTFrame) -> [(EPUBImageRun, CGRect)] {
        guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return [] }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        var result: [(EPUBImageRun, CGRect)] = []
        let key = EPUBAttribute.image.rawValue
        for (index, line) in lines.enumerated() {
            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { continue }
            for run in runs {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard let image = attributes[key] as? EPUBImageRun else { continue }
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), &ascent, &descent, nil))
                let x = CTLineGetOffsetForStringIndex(line, CTRunGetStringRange(run).location, nil)
                let origin = origins[index]
                result.append((image, CGRect(x: origin.x + x, y: origin.y - descent, width: width, height: ascent + descent)))
            }
        }
        return result
    }

    // MARK: - 点击命中

    struct Hit {
        var link: EPUBLinkTarget?
        var image: EPUBImageRun?
    }

    /// 页面坐标上的点落在哪个链接 / 图片上。
    func hit(at point: CGPoint) -> Hit {
        guard let page else { return Hit() }
        if let image = page.fullPageImage { return Hit(link: nil, image: image) }
        guard let layout else { return Hit() }
        let rect = part == .contentOnly
            ? CGRect(x: geometry.contentRect.minX, y: 0, width: geometry.contentRect.width, height: geometry.contentRect.height)
            : geometry.contentRect
        let local = CGPoint(x: point.x - rect.minX, y: rect.height - (point.y - rect.minY))
        let string = layout.content.attributedString
        if page.frame == nil {
            for (image, imageRect) in Self.imageRuns(lines: page.lines, height: rect.height) where imageRect.insetBy(dx: -6, dy: -6).contains(local) {
                return Hit(link: nil, image: image)
            }
            for item in page.lines {
                let baselineY = rect.height - item.baseline
                let box = CGRect(x: item.x, y: baselineY - item.descent - 4, width: item.width, height: item.ascent + item.descent + 8)
                guard box.contains(local) else { continue }
                let stringIndex = CTLineGetStringIndexForPosition(item.line, CGPoint(x: local.x - item.x, y: 0))
                for candidate in [stringIndex, stringIndex - 1] where candidate >= 0 && candidate < string.length {
                    if let link = string.attribute(EPUBAttribute.link, at: candidate, effectiveRange: nil) as? EPUBLinkTarget {
                        return Hit(link: link, image: nil)
                    }
                }
                return Hit()
            }
            return Hit()
        }
        guard let frame = page.frame else { return Hit() }
        for (image, imageRect) in Self.imageRuns(in: frame) where imageRect.insetBy(dx: -6, dy: -6).contains(local) {
            return Hit(link: nil, image: image)
        }
        guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return Hit() }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        for (index, line) in lines.enumerated() {
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            let origin = origins[index]
            let box = CGRect(x: origin.x, y: origin.y - descent - 4, width: width, height: ascent + descent + 8)
            guard box.contains(local) else { continue }
            let stringIndex = CTLineGetStringIndexForPosition(line, CGPoint(x: local.x - origin.x, y: 0))
            for candidate in [stringIndex, stringIndex - 1] where candidate >= 0 && candidate < string.length {
                if let link = string.attribute(EPUBAttribute.link, at: candidate, effectiveRange: nil) as? EPUBLinkTarget {
                    return Hit(link: link, image: nil)
                }
            }
            return Hit()
        }
        return Hit()
    }
}

/// 仿真翻页（UIPageViewController 卷页）里的一页。
final class EPUBPageHostController: UIViewController {
    let spine: Int
    let page: Int
    let pageView: EPUBPageView

    init(spine: Int, page: Int, pageView: EPUBPageView) {
        self.spine = spine
        self.page = page
        self.pageView = pageView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = pageView
    }
}

/// 把阅读设置里的正则高亮规则（ReaderHighlightStore）用在 EPUB 引擎的文字上：
/// 用同一套 ReaderHighlighter 在纯文字上跑一遍，再把结果（文字颜色、底色 / 背景图、下划线、删除线）换成引擎能画的范围。
/// 字体、字号类的规则会改变排版，EPUB 里不生效（只上色）。
@MainActor
enum EPUBHighlightSpans {
    static func make(text: String, foreground: UIColor) -> [EPUBDecorationSpan] {
        let store = ReaderHighlightStore.shared
        let rules = store.rules.filter(\.enabled)
        guard store.enabled, !rules.isEmpty, !text.isEmpty else { return [] }
        let attributed = NSMutableAttributedString(string: text)
        let full = NSRange(location: 0, length: attributed.length)
        guard ReaderHighlighter.apply(rules: rules, to: attributed, in: full, foreground: foreground) > 0 else { return [] }
        var spans: [EPUBDecorationSpan] = []
        attributed.enumerateAttributes(in: full, options: []) { attributes, range, _ in
            let color = attributes[.foregroundColor] as? UIColor
            let drawing = attributes[.readerHighlight] as? ReaderHighlightDrawing
            let underlineStyle = (attributes[.underlineStyle] as? NSNumber)?.intValue ?? 0
            let strikeStyle = (attributes[.strikethroughStyle] as? NSNumber)?.intValue ?? 0
            guard color != nil || drawing != nil || underlineStyle != 0 || strikeStyle != 0 else { return }
            let pattern = NSUnderlineStyle.patternDash.rawValue | NSUnderlineStyle.patternDot.rawValue
            var span = EPUBDecorationSpan(range: range, color: color, drawing: drawing)
            if underlineStyle != 0 { span.underline = (attributes[.underlineColor] as? UIColor) ?? color ?? foreground }
            if strikeStyle != 0 { span.strike = (attributes[.strikethroughColor] as? UIColor) ?? color ?? foreground }
            span.dashed = ((underlineStyle | strikeStyle) & pattern) != 0
            if let wavy = drawing?.wavyUnderline, span.underline == nil { span.underline = wavy }
            if let wavy = drawing?.wavyStrike, span.strike == nil { span.strike = wavy }
            spans.append(span)
        }
        return spans
    }
}

/// EPUB 的替换净化 / 繁简转换处理器缓存：规则和设置不变时复用同一个（正则只编译一次，排版缓存也能继续用）。
@MainActor
enum EPUBTextTransformCache {
    private static var lastKey = ""
    private static var lastValue: EPUBTextTransformer?

    static func transformer(book: Book, rules: [ReplaceRule], converter: Int) -> EPUBTextTransformer? {
        var key = "\(book.name)|\(book.origin)|\(converter)"
        for rule in rules where rule.isEnabled && rule.scopeContent {
            key += "|\(rule.id):\(rule.sortOrder):\(rule.isRegex):\(rule.pattern)=>\(rule.replacement)@\(rule.scope ?? "")!\(rule.excludeScope ?? "")"
        }
        if key == lastKey { return lastValue }
        lastKey = key
        lastValue = ContentSanitizer.epubTextTransformer(book: book, rules: rules, converter: converter)
        return lastValue
    }
}

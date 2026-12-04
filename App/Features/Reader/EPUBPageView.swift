import CoreText
import UIKit

/// 页面几何：整页大小、正文区、页眉区、页脚区（都在页面坐标里）。
struct EPUBPageGeometry: Equatable {
    var size: CGSize
    var contentRect: CGRect
    var headerRect: CGRect
    var footerRect: CGRect
}

/// 页面外观：背景、文字颜色、背景图、页眉页脚开关。
struct EPUBPageAppearance {
    var background: UIColor
    var text: UIColor
    var backgroundImage: UIImage?
    var showsHeader: Bool
    var showsFooter: Bool
}

/// 页眉页脚上的文字。
struct EPUBPageChrome: Equatable {
    var title: String
    var pageText: String
    var percent: String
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

    private func drawChrome() {
        let color = appearance.text.withAlphaComponent(0.5)
        let font = UIFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        let left = NSMutableParagraphStyle()
        left.lineBreakMode = .byTruncatingTail
        let right = NSMutableParagraphStyle()
        right.alignment = .right
        if appearance.showsHeader, !chrome.title.isEmpty {
            let rect = geometry.headerRect.insetBy(dx: 0, dy: max((geometry.headerRect.height - 15) / 2, 0))
            (chrome.title as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: left])
        }
        if appearance.showsFooter {
            let rect = geometry.footerRect.insetBy(dx: 0, dy: max((geometry.footerRect.height - 15) / 2, 0))
            let time = Self.timeFormatter.string(from: Date())
            let leftText = chrome.pageText.isEmpty ? chrome.percent : "\(chrome.pageText) · \(chrome.percent)"
            (leftText as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: left])
            // 右侧：时间 + 电池
            let batteryWidth: CGFloat = 22
            let timeRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width - batteryWidth - 6, height: rect.height)
            (time as NSString).draw(in: timeRect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: right])
            drawBattery(in: CGRect(x: rect.maxX - batteryWidth, y: rect.midY - 5, width: batteryWidth - 2, height: 10), color: color)
        }
    }

    private func drawBattery(in rect: CGRect, color: UIColor) {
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
        UIBezierPath(roundedRect: CGRect(x: inner.minX, y: inner.minY, width: max(inner.width * fraction, 0.5), height: inner.height),
                     cornerRadius: 1.2).fill()
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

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
                context.setFillColor(themeColor)
                context.setStrokeColor(themeColor)
                context.textPosition = CGPoint(x: item.x, y: baselineY)
                CTRunDraw(run, context, CFRange(location: 0, length: 0))
                if let style = attributes[underlineKey] as? NSNumber, style.intValue != 0 {
                    // CTRunDraw 不画下划线：自己画。
                    let range = CTRunGetStringRange(run)
                    let x0 = CTLineGetOffsetForStringIndex(item.line, range.location, nil)
                    let x1 = CTLineGetOffsetForStringIndex(item.line, range.location + range.length, nil)
                    let runColor = attributes[colorKey].map { $0 as! CGColor } ?? themeColor
                    context.setFillColor(runColor)
                    context.fill(CGRect(x: item.x + x0, y: baselineY - max(item.descent * 0.55, 1.5), width: max(x1 - x0, 0), height: 0.8))
                }
            }
        }
        context.setFillColor(themeColor)
        drawImages(Self.imageRuns(lines: lines, height: height), context: context)
        context.restoreGState()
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

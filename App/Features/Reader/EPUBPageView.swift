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
    /// 波浪线（高亮规则 CSS text-decoration-style: wavy）。
    var wavy = false
    /// 渐变文字（高亮规则 CSS color: linear-gradient(...)）：从匹配的第一个字渐变到最后一个字。
    var gradient: (angle: CGFloat, colors: [UIColor])?
    /// 朗读高亮：连书里自带颜色的字也改成这个颜色（正则高亮只给使用主题颜色的字上色）。
    var overridesColor = false
    /// 标注的高亮底色（选中文字「高亮」）：在文字下面画一块半透明色块。
    var fill: UIColor?
    /// 下划线粗细（标注的「底线」粗一些）。
    var underlineWidth: CGFloat = 0.8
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
    /// 朗读中的句段（本章字符范围）：这段文字改用高亮色画，跟读时看得出读到哪里。
    /// 和书源书 / TXT 的文字阅读页同一种样式（改文字颜色，不画色块），见 ReaderTextView.updateSpeechHighlight。
    var highlight: NSRange?
    var highlightColor: UIColor = .systemRed

    /// 朗读高亮当作一条「只改文字颜色」的高亮规则，放在最后（压过正则高亮的颜色）。
    private func spansWithSpeechHighlight(_ spans: [EPUBDecorationSpan], in pageRange: NSRange) -> [EPUBDecorationSpan] {
        guard let highlight, highlight.length > 0, NSIntersectionRange(highlight, pageRange).length > 0 else { return spans }
        return spans + [EPUBDecorationSpan(range: highlight, color: highlightColor, overridesColor: true)]
    }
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
        if part == .full { drawChapterBackgroundImage(context) }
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

    /// 深色主题：主题文字是浅色的。
    private var isDarkAppearance: Bool {
        var white: CGFloat = 0
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        if appearance.text.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            return 0.299 * red + 0.587 * green + 0.114 * blue > 0.5
        }
        appearance.text.getWhite(&white, alpha: &alpha)
        return white > 0.5
    }

    /// 深色主题下不画书里的浅色底色（浅底 + 浅字看不清）；深色底色（章节序号的色块等）照画。
    private func usableBackground(_ color: CGColor) -> CGColor? {
        guard isDarkAppearance,
              let rgb = color.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)?.components,
              rgb.count >= 3 else { return color }
        let luminance = 0.299 * rgb[0] + 0.587 * rgb[1] + 0.114 * rgb[2]
        return luminance > 0.55 ? nil : color
    }

    /// 书里给有文字的页面设的背景图（body { background: url(...) no-repeat bottom right; background-size: auto 55% }）：
    /// 这一章每页都在文字下面画（参考 Yuedu-reader 原版排版把 body 背景铺在整页上的效果，自行实现）。
    private func drawChapterBackgroundImage(_ context: CGContext) {
        guard let background = layout?.content.pageBackground, let publication else { return }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        guard let image = publication.image(at: background.path, maxPixel: Int(max(bounds.width, bounds.height) * scale)),
              image.width > 0, image.height > 0 else { return }
        let natural = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let target = background.rect(in: bounds, imageSize: natural)
        guard target.width > 1, target.height > 1 else { return }
        context.saveGState()
        context.clip(to: bounds)
        context.interpolationQuality = .high
        // 深色主题（浅色字）：书里的背景图是给浅色纸配的，压淡画，文字才看得清。
        if isDarkAppearance { context.setAlpha(0.25) }
        if background.repeats {
            var y = target.minY
            while y > bounds.minY { y -= target.height }
            while y < bounds.maxY {
                var x = target.minX
                while x > bounds.minX { x -= target.width }
                while x < bounds.maxX {
                    UIImage(cgImage: image).draw(in: CGRect(x: x, y: y, width: target.width, height: target.height))
                    x += target.width
                }
                y += target.height
            }
        } else {
            UIImage(cgImage: image).draw(in: target)
        }
        context.restoreGState()
    }

    /// 书里块级元素的底色和边框（EPUBBlockBox）：按本页上这个块占的行画（UIKit 坐标，正文区原点 origin）。
    /// 块从上一页延续过来时不画上边框，延续到下一页时不画下边框，像书页被切开一样。
    private func drawBlockBoxes(_ lines: [EPUBLaidLine], origin: CGPoint, height: CGFloat, context: CGContext) {
        guard let string = layout?.content.attributedString, let page, !lines.isEmpty else { return }
        struct Extent { var box: EPUBBlockBox; var top: CGFloat; var bottom: CGFloat }
        var extents: [ObjectIdentifier: Extent] = [:]
        for line in lines {
            let range = NSIntersectionRange(line.range, NSRange(location: 0, length: string.length))
            guard range.length > 0 else { continue }
            let top = line.baseline - line.ascent
            let bottom = line.baseline + line.descent
            string.enumerateAttribute(EPUBAttribute.blocks, in: range, options: []) { value, _, _ in
                guard let boxes = value as? [EPUBBlockBox] else { return }
                for box in boxes where box.drawsSomething {
                    let key = ObjectIdentifier(box)
                    if var extent = extents[key] {
                        extent.top = min(extent.top, top)
                        extent.bottom = max(extent.bottom, bottom)
                        extents[key] = extent
                    } else {
                        extents[key] = Extent(box: box, top: top, bottom: bottom)
                    }
                }
            }
        }
        guard !extents.isEmpty else { return }
        let width = geometry.contentRect.width
        let theme = appearance.text.cgColor
        // 由里往外算每个盒子的上下边：外层盒子包住里层盒子（连同里层的内边距和边框），
        // 例如内容简介的 div（粗线）包着 p（细线），粗线要画在细线外面。
        struct Placed { var box: EPUBBlockBox; var top: CGFloat; var bottom: CGFloat; var startsHere: Bool; var endsHere: Bool }
        var placed: [Placed] = []
        for extent in extents.values.sorted(by: { $0.box.depth > $1.box.depth }) {
            let box = extent.box
            var contentTop = extent.top
            var contentBottom = extent.bottom
            for inner in placed where inner.box.depth > box.depth && box.range.location != NSNotFound
                && NSIntersectionRange(inner.box.range, box.range).length == inner.box.range.length {
                contentTop = min(contentTop, inner.top)
                contentBottom = max(contentBottom, inner.bottom)
            }
            let startsHere = box.range.location == NSNotFound || box.range.location >= page.range.location
            let endsHere = box.range.location == NSNotFound || NSMaxRange(box.range) <= NSMaxRange(page.range)
            // 边框、内边距不超出正文区（落在页底的框不压到页脚 / 滚动模式的下一页上）。
            let top = startsHere ? max(contentTop - box.paddingTop - (box.top?.width ?? 0), 0) : min(contentTop, 0)
            let bottom = endsHere ? min(contentBottom + box.paddingBottom + (box.bottom?.width ?? 0), height) : max(contentBottom, height)
            placed.append(Placed(box: box, top: top, bottom: bottom, startsHere: startsHere, endsHere: endsHere))
        }
        for item in placed.sorted(by: { $0.box.depth < $1.box.depth }) {
            let box = item.box
            let startsHere = item.startsHere
            let endsHere = item.endsHere
            let top = item.top
            let bottom = item.bottom
            let x0 = min(max(box.left, 0), width)
            let x1 = max(min(width - box.right, width), x0)
            let rect = CGRect(x: origin.x + x0, y: origin.y + max(top, -geometry.contentRect.minY), width: x1 - x0,
                              height: max(bottom - max(top, -geometry.contentRect.minY), 0))
            guard rect.width > 0.5, rect.height > 0.5 else { continue }
            let radius = min(box.cornerRadius, rect.height / 2, rect.width / 2)
            if let background = box.background.flatMap(usableBackground) {
                context.setFillColor(background)
                if radius > 0.5 {
                    context.addPath(UIBezierPath(roundedRect: rect, cornerRadius: radius).cgPath)
                    context.fillPath()
                } else {
                    context.fill(rect)
                }
            }
            if startsHere, let side = box.top {
                Self.strokeBorder(side, from: CGPoint(x: rect.minX, y: rect.minY), to: CGPoint(x: rect.maxX, y: rect.minY),
                                  inward: CGVector(dx: 0, dy: 1), theme: theme, context: context, page: appearance.background.cgColor)
            }
            if endsHere, let side = box.bottom {
                Self.strokeBorder(side, from: CGPoint(x: rect.minX, y: rect.maxY), to: CGPoint(x: rect.maxX, y: rect.maxY),
                                  inward: CGVector(dx: 0, dy: -1), theme: theme, context: context, page: appearance.background.cgColor)
            }
            if let side = box.leftSide {
                Self.strokeBorder(side, from: CGPoint(x: rect.minX, y: rect.minY), to: CGPoint(x: rect.minX, y: rect.maxY),
                                  inward: CGVector(dx: 1, dy: 0), theme: theme, context: context, page: appearance.background.cgColor)
            }
            if let side = box.rightSide {
                Self.strokeBorder(side, from: CGPoint(x: rect.maxX, y: rect.minY), to: CGPoint(x: rect.maxX, y: rect.maxY),
                                  inward: CGVector(dx: -1, dy: 0), theme: theme, context: context, page: appearance.background.cgColor)
            }
        }
    }

    static func luminance(_ color: CGColor) -> CGFloat {
        guard let c = color.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)?.components,
              c.count >= 3 else { return color.components?.first ?? 0 }
        return 0.299 * c[0] + 0.587 * c[1] + 0.114 * c[2]
    }

    /// 一条边框线：从 a 到 b，往 inward 方向占 side.width 的宽度（实线、双线、点线、虚线）。
    /// 坐标系无所谓 y 向上还是向下（横排页的 <hr> 在 CoreText 坐标里也用它画）。
    static func strokeBorder(_ side: EPUBBorderSide, from a: CGPoint, to b: CGPoint, inward: CGVector, theme: CGColor, context: CGContext,
                             page: CGColor? = nil) {
        var color = side.color ?? theme
        // 边框保留书里写的颜色；和页面底色太接近时：
        // · 白色 / 近白的线在浅色页面上本来就是「看不见的分隔」（书是按白纸写的），不画，不再画成一条主题色粗条；
        // · 其余（深色主题下的黑线、深蓝线）改用主题文字色，看得见又不刺眼。
        if let page, side.color != nil, abs(luminance(color) - luminance(page)) < 0.22 {
            if luminance(color) > 0.9 { return }
            color = theme.copy(alpha: 0.6) ?? theme
        }
        let w = max(side.width, 0.5)
        let horizontal = abs(b.x - a.x) >= abs(b.y - a.y)
        // 线带的矩形（从边缘往里 w）。
        func band(offset: CGFloat, thickness: CGFloat) -> CGRect {
            if horizontal {
                let y = inward.dy >= 0 ? a.y + offset : a.y - offset - thickness
                return CGRect(x: min(a.x, b.x), y: y, width: abs(b.x - a.x), height: thickness)
            }
            let x = inward.dx >= 0 ? a.x + offset : a.x - offset - thickness
            return CGRect(x: x, y: min(a.y, b.y), width: thickness, height: abs(b.y - a.y))
        }
        context.saveGState()
        context.setFillColor(color)
        context.setStrokeColor(color)
        switch side.style {
        case 1 where w >= 2.5:
            // 双线：两条各占三分之一，中间空三分之一。
            let line = max(w / 3, 0.8)
            context.fill(band(offset: 0, thickness: line))
            context.fill(band(offset: w - line, thickness: line))
        case 2, 3:
            let rect = band(offset: 0, thickness: w)
            let start = horizontal ? CGPoint(x: rect.minX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.minY)
            let end = horizontal ? CGPoint(x: rect.maxX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.maxY)
            context.setLineWidth(max(w, 0.8))
            if side.style == 2 {
                // 点线：圆点，间隔约等于点的大小。
                context.setLineCap(.round)
                context.setLineDash(phase: 0, lengths: [0.01, max(w, 0.8) * 2.4])
            } else {
                context.setLineCap(.butt)
                context.setLineDash(phase: 0, lengths: [max(w * 3, 3), max(w * 2, 2.5)])
            }
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        default:
            context.fill(band(offset: 0, thickness: w))
        }
        context.restoreGState()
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
        guard let image = Self.cgImage(for: run, publication: publication, maxPixel: max(maxPixel, 64)) else { return }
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

    /// 一行里的行内底色（CSS background-color，章节序号「第一章」的色块）：相邻、同一底色同一内边距的几个 CTRun
    /// 合成一块，只画一个圆角矩形；左内边距只加在这段底色的开头（排版时已在前一个字后面留了等宽空当）。
    /// 调用时上下文已经翻转成 CoreText 坐标（y 向上）。
    private func drawInlineBackgrounds(runs: [CTRun], item: EPUBLaidLine, baselineY: CGFloat, context: CGContext) {
        struct Segment {
            var color: CGColor
            var inline: EPUBInlineBox?
            var start: Int
            var end: Int
            var x0: CGFloat
            var x1: CGFloat
            var ascent: CGFloat
            var descent: CGFloat
        }
        var segments: [Segment] = []
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let raw = attributes[EPUBAttribute.background.rawValue],
                  CFGetTypeID(raw as CFTypeRef) == CGColor.typeID,
                  let color = usableBackground(raw as! CGColor) else { continue }
            let range = CTRunGetStringRange(run)
            let x0 = CTLineGetOffsetForStringIndex(item.line, range.location, nil)
            let x1 = CTLineGetOffsetForStringIndex(item.line, range.location + range.length, nil)
            let inline = attributes[EPUBAttribute.inlineBox.rawValue] as? EPUBInlineBox
            let font = attributes[kCTFontAttributeName as String].map { $0 as! CTFont }
            let ascent = inline != nil ? (font.map { CTFontGetAscent($0) } ?? item.ascent) : item.ascent
            let descent = inline != nil ? (font.map { CTFontGetDescent($0) } ?? item.descent) : item.descent
            if var last = segments.last, last.end == range.location, last.color == color,
               (last.inline == nil) == (inline == nil),
               last.inline.map({ old in inline.map { $0.paddingX == old.paddingX && $0.paddingY == old.paddingY && $0.cornerRadius == old.cornerRadius } ?? false }) ?? true {
                last.end = range.location + range.length
                last.x0 = min(last.x0, x0, x1)
                last.x1 = max(last.x1, x0, x1)
                last.ascent = max(last.ascent, ascent)
                last.descent = max(last.descent, descent)
                segments[segments.count - 1] = last
            } else {
                segments.append(Segment(color: color, inline: inline, start: range.location, end: range.location + range.length,
                                        x0: min(x0, x1), x1: max(x0, x1), ascent: ascent, descent: descent))
            }
        }
        guard !segments.isEmpty else { return }
        for segment in segments {
            context.setFillColor(segment.color)
            guard let inline = segment.inline else {
                context.fill(CGRect(x: item.x + segment.x0, y: baselineY - item.descent,
                                    width: max(segment.x1 - segment.x0, 0), height: item.ascent + item.descent))
                continue
            }
            var effective = NSRange()
            if let string = layout?.content.attributedString, segment.start < string.length {
                let lower = max(segment.start - 4000, 0)
                let window = NSRange(location: lower, length: min(segment.start + 4000, string.length) - lower)
                _ = string.attribute(EPUBAttribute.inlineBox, at: segment.start, longestEffectiveRange: &effective, in: window)
            }
            let padL = segment.start <= effective.location ? inline.paddingX : 0
            let rect = CGRect(x: item.x + segment.x0 - padL, y: baselineY - segment.descent - inline.paddingY,
                              width: max(segment.x1 - segment.x0, 0) + padL,
                              height: segment.ascent + segment.descent + inline.paddingY * 2)
            let radius = min(inline.cornerRadius, rect.height / 2, rect.width / 2)
            if radius > 0.3 {
                context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.fillPath()
            } else {
                context.fill(rect)
            }
        }
    }

    /// 横排：逐行逐段（CTRun）绘制。
    /// 每段文字之前都把填充色重设为主题文字颜色——CoreText 画带颜色的段（红色标题、绿色强调）时会把
    /// 上下文的填充色改掉且不恢复，之后「使用上下文颜色」的正文就跟着变红（章首页整页红字的原因）。
    private func drawLines(_ lines: [EPUBLaidLine], at origin: CGPoint, height: CGFloat, context: CGContext) {
        // 本页涉及的正则高亮（按位置排好，只取和本页相交的）。
        var spans: [EPUBDecorationSpan] = []
        if let first = lines.first, let last = lines.last {
            let pageRange = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
            spans = decorations.filter { NSIntersectionRange($0.range, pageRange).length > 0 }
            spans = spansWithSpeechHighlight(spans, in: pageRange)
        }
        drawBlockBoxes(lines, origin: origin, height: height, context: context)
        if !spans.isEmpty { drawDecorationBackgrounds(spans, lines: lines, origin: origin, context: context) }
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y + height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        let themeColor = appearance.text.cgColor
        let rubyKey = kCTRubyAnnotationAttributeName as String
        let underlineKey = kCTUnderlineStyleAttributeName as String
        let colorKey = kCTForegroundColorAttributeName as String
        // 主题色的分隔线淡一些（和正文同色太重）；书里写了颜色的按原色。
        let ruleThemeColor = appearance.text.withAlphaComponent(0.45).cgColor
        var drawnRuleLines = Set<Int>()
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
            // 行内底色先按「同一段底色」合并后整块画一次：一段文字会被拆成几个 CTRun（最后一个字加了字距、
            // 字体回退等），之前每个 run 各画一个圆角色块，「第四章」就成了「第四」「章」两块，中间有一道缝。
            drawInlineBackgrounds(runs: runs, item: item, baselineY: baselineY, context: context)
            for run in runs {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                if attributes[EPUBAttribute.image.rawValue] != nil || attributes[EPUBAttribute.tableRow.rawValue] != nil { continue }
                if let rule = attributes[EPUBAttribute.rule.rawValue] as? EPUBRule {
                    // <hr>：不画「―――」这几个字，画一条贯穿整行的线（书里的粗细、颜色、点线 / 实线）。
                    if !drawnRuleLines.contains(item.range.location) {
                        drawnRuleLines.insert(item.range.location)
                        let width = geometry.contentRect.width
                        let x0 = min(max(rule.left, 0), width)
                        let x1 = max(min(width - rule.right, width), x0)
                        let y = baselineY + (item.ascent - item.descent) / 2 + rule.side.width / 2
                        Self.strokeBorder(rule.side, from: CGPoint(x: x0, y: y), to: CGPoint(x: x1, y: y),
                                          inward: CGVector(dx: 0, dy: -1), theme: ruleThemeColor, context: context)
                    }
                    continue
                }
                let stringRange = CTRunGetStringRange(run)
                let runX0 = CTLineGetOffsetForStringIndex(item.line, stringRange.location, nil)
                let runX1 = CTLineGetOffsetForStringIndex(item.line, stringRange.location + stringRange.length, nil)
                context.setFillColor(themeColor)
                context.setStrokeColor(themeColor)
                context.textPosition = CGPoint(x: item.x, y: baselineY)
                let colored = spans.contains(where: { $0.color != nil })
                    && (attributes[colorKey] == nil || spans.contains(where: {
                        $0.overridesColor && NSIntersectionRange($0.range, NSRange(location: stringRange.location, length: stringRange.length)).length > 0
                    }))
                if colored {
                    drawRun(run, coloredBy: spans, themeColor: themeColor, context: context)
                } else {
                    CTRunDraw(run, context, CFRange(location: 0, length: 0))
                }
                if let offset = attributes[EPUBAttribute.syntheticBold.rawValue] as? NSNumber, offset.doubleValue > 0 {
                    // 伪粗体：字体没有粗体字形时错开一点再画一遍（参考 Yuedu-reader 的 SyntheticBoldPass，自行实现）。
                    context.textPosition = CGPoint(x: item.x + CGFloat(offset.doubleValue), y: baselineY)
                    context.setFillColor(attributes[colorKey].map { $0 as! CGColor } ?? themeColor)
                    if colored {
                        drawRun(run, coloredBy: spans, themeColor: themeColor, context: context)
                    } else {
                        CTRunDraw(run, context, CFRange(location: 0, length: 0))
                    }
                    context.textPosition = CGPoint(x: item.x, y: baselineY)
                }
                let decorationStyle = (attributes[EPUBAttribute.decorationStyle.rawValue] as? NSNumber)?.intValue ?? 0
                if let style = attributes[underlineKey] as? NSNumber, style.intValue != 0 {
                    // CTRunDraw 不画下划线：自己画（书里的 text-decoration-style：双线、点线、虚线、波浪线）。
                    let runColor = attributes[colorKey].map { $0 as! CGColor } ?? themeColor
                    Self.strokeDecoration(from: item.x + runX0, to: item.x + runX1, y: baselineY - max(item.descent * 0.55, 1.5),
                                          color: runColor, style: decorationStyle, downward: true, context: context)
                }
                if attributes[EPUBAttribute.strike.rawValue] != nil {
                    // CSS text-decoration: line-through（CTRunDraw 不画删除线）。
                    let runColor = attributes[colorKey].map { $0 as! CGColor } ?? themeColor
                    Self.strokeDecoration(from: item.x + runX0, to: item.x + runX1, y: baselineY + item.ascent * 0.32,
                                          color: runColor, style: decorationStyle, downward: false, context: context)
                }
            }
        }
        drawLineDecorations(spans, lines: lines, height: height, themeColor: appearance.text, context: context)
        if spans.contains(where: { $0.gradient != nil }) { drawGradientText(spans, lines: lines, height: height, context: context) }
        context.setFillColor(themeColor)
        drawImages(Self.imageRuns(lines: lines, height: height), context: context)
        drawTableRows(lines: lines, height: height, themeColor: themeColor, context: context)
        context.restoreGState()
    }

    /// 线条：0 实线、1 双线、2 点线、3 虚线、4 波浪线（CoreText 坐标，y 是线的位置）。
    static func strokeDecoration(from x0: CGFloat, to x1: CGFloat, y: CGFloat, color: CGColor, style: Int, downward: Bool,
                                 context: CGContext, thickness: CGFloat = 0.8) {
        guard x1 - x0 > 0.5 else { return }
        context.setFillColor(color)
        switch style {
        case 1:
            let gap: CGFloat = downward ? -2 : 2
            context.fill(CGRect(x: x0, y: y, width: x1 - x0, height: thickness))
            context.fill(CGRect(x: x0, y: y + gap, width: x1 - x0, height: thickness))
        case 2, 3:
            let dash: CGFloat = style == 2 ? 1.2 : 3.5
            let step: CGFloat = style == 2 ? 2.6 : 5.5
            var x = x0
            while x < x1 {
                context.fill(CGRect(x: x, y: y, width: min(dash, x1 - x), height: max(thickness, style == 2 ? 1.2 : thickness)))
                x += step
            }
        case 4:
            let path = ReaderHighlightDrawing.wave(from: x0, to: x1, y: y, amplitude: 1.1)
            context.saveGState()
            context.addPath(path)
            context.setStrokeColor(color)
            context.setLineWidth(max(thickness, 0.9))
            context.setLineCap(.round)
            context.strokePath()
            context.restoreGState()
        default:
            context.fill(CGRect(x: x0, y: y, width: x1 - x0, height: thickness))
        }
    }

    /// 高亮规则的渐变文字：字形轮廓做裁剪，在里面画渐变；颜色从匹配的第一个字连续变到最后一个字（跨行也连续）。
    private func drawGradientText(_ spans: [EPUBDecorationSpan], lines: [EPUBLaidLine], height: CGFloat, context: CGContext) {
        for span in spans {
            guard let gradient = span.gradient, span.range.length > 0 else { continue }
            for item in lines {
                let part = NSIntersectionRange(item.range, span.range)
                guard part.length > 0, let runs = CTLineGetGlyphRuns(item.line) as? [CTRun] else { continue }
                let baselineY = height - item.baseline
                let path = CGMutablePath()
                for run in runs {
                    let count = CTRunGetGlyphCount(run)
                    guard count > 0 else { continue }
                    let attributes = CTRunGetAttributes(run) as NSDictionary
                    guard attributes[EPUBAttribute.image.rawValue] == nil,
                          let fontValue = attributes[kCTFontAttributeName as String] else { continue }
                    let font = fontValue as! CTFont
                    var glyphs = [CGGlyph](repeating: 0, count: count)
                    var positions = [CGPoint](repeating: .zero, count: count)
                    var indices = [CFIndex](repeating: 0, count: count)
                    CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
                    CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
                    CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
                    for index in 0..<count where NSLocationInRange(indices[index], part) {
                        var transform = CGAffineTransform(translationX: item.x + positions[index].x, y: baselineY + positions[index].y)
                        if let outline = CTFontCreatePathForGlyph(font, glyphs[index], &transform) { path.addPath(outline) }
                    }
                }
                guard !path.isEmpty, let box = Self.box(of: part, in: item) else { continue }
                // 行内坐标（y 向下）换成 CoreText 坐标（y 向上）。
                var rect = CGRect(x: box.minX, y: height - box.maxY, width: box.width, height: box.height).union(path.boundingBoxOfPath)
                let f0 = CGFloat(part.location - span.range.location) / CGFloat(span.range.length)
                let f1 = CGFloat(NSMaxRange(part) - span.range.location) / CGFloat(span.range.length)
                let horizontal = abs(sin(gradient.angle * .pi / 180)) > 0.7
                if horizontal, f1 - f0 > 0.01, f1 - f0 < 0.999 {
                    // 这一行只是整个匹配的一段：把渐变拉长到整个匹配的长度，只露出这一段对应的颜色。
                    let full = rect.width / (f1 - f0)
                    rect = CGRect(x: rect.minX - full * f0, y: rect.minY, width: full, height: rect.height)
                }
                context.saveGState()
                context.addPath(path)
                context.clip()
                // CoreText 坐标 y 向上：角度上下翻转。
                ReaderHighlightDrawing.drawGradient(colors: gradient.colors, angle: 180 - gradient.angle, in: rect, context: context)
                context.restoreGState()
            }
        }
    }

    /// 表格行：单元格底色、文字（CTFrame）、单元格里的图片、网格线。
    private func drawTableRows(lines: [EPUBLaidLine], height: CGFloat, themeColor: CGColor, context: CGContext) {
        let key = EPUBAttribute.tableRow.rawValue
        for item in lines {
            guard let runs = CTLineGetGlyphRuns(item.line) as? [CTRun] else { continue }
            for run in runs {
                guard let row = (CTRunGetAttributes(run) as NSDictionary)[key] as? EPUBTableRow else { continue }
                let x = item.x + CTLineGetOffsetForStringIndex(item.line, CTRunGetStringRange(run).location, nil)
                let bottom = height - item.baseline
                Self.draw(row, at: CGPoint(x: x, y: bottom), themeColor: themeColor, publication: publication, context: context)
            }
        }
    }

    /// 画一行表格（CoreText 坐标，origin 是这一行的左下角）。跨行（rowspan）的单元格从本行顶部往下画满它跨的几行，
    /// 网格线按单元格画：被跨行单元格盖住的那段横线不画。
    static func draw(_ row: EPUBTableRow, at origin: CGPoint, themeColor: CGColor, publication: EPUBPublication?, context: CGContext) {
        context.saveGState()
        let rowTop = origin.y + row.height
        let rowRect = CGRect(x: origin.x, y: origin.y, width: row.width, height: row.height)
        let drawnRect = CGRect(x: origin.x, y: rowTop - row.drawnHeight, width: row.width, height: row.drawnHeight)
        context.clip(to: drawnRect.insetBy(dx: -1, dy: -1))
        for cell in row.cells {
            let cellRect = CGRect(x: origin.x + cell.x, y: rowTop - cell.height, width: cell.width, height: cell.height)
            if let background = cell.background {
                context.setFillColor(background)
                context.fill(cellRect)
            } else if cell.header, row.bordered {
                context.setFillColor(themeColor.copy(alpha: 0.06) ?? themeColor)
                context.fill(cellRect)
            }
        }
        let scale = UIScreen.main.scale
        for cell in row.cells where cell.text.length > 0 {
            let textRect = row.textRect(of: cell, originX: origin.x, rowTop: rowTop)
            let frame = cellFrame(cell, textRect: textRect)
            context.textMatrix = .identity
            context.setFillColor(themeColor)
            context.setStrokeColor(themeColor)
            CTFrameDraw(frame, context)
            for (image, rect) in imageRuns(in: frame) where !image.fullPage {
                let target = rect.offsetBy(dx: textRect.minX, dy: textRect.minY)
                if let picture = cgImage(for: image, publication: publication, maxPixel: max(Int(max(target.width, target.height) * scale), 32)) {
                    context.interpolationQuality = .high
                    context.draw(picture, in: target)
                }
            }
        }
        if row.bordered {
            let color = row.borderColor ?? themeColor.copy(alpha: 0.45) ?? themeColor
            context.setFillColor(color)
            let line: CGFloat = 0.6
            // 本行底边：整条横线，去掉被往下跨行的单元格盖住的几段。
            var segments: [(CGFloat, CGFloat)] = [(rowRect.minX, rowRect.maxX)]
            for gap in row.bottomGaps {
                let g0 = origin.x + gap.minX + line, g1 = origin.x + gap.maxX - line
                segments = segments.flatMap { segment -> [(CGFloat, CGFloat)] in
                    guard g1 > segment.0, g0 < segment.1 else { return [segment] }
                    return [(segment.0, max(g0, segment.0)), (min(g1, segment.1), segment.1)].filter { $0.1 - $0.0 > 0.3 }
                }
            }
            for segment in segments { context.fill(CGRect(x: segment.0, y: rowRect.minY, width: segment.1 - segment.0, height: line)) }
            if row.isFirst { context.fill(CGRect(x: rowRect.minX, y: rowTop - line, width: rowRect.width, height: line)) }
            context.fill(CGRect(x: rowRect.minX, y: rowRect.minY, width: line, height: rowRect.height))
            for cell in row.cells {
                let bottom = rowTop - cell.height
                context.fill(CGRect(x: origin.x + cell.x + cell.width - line, y: bottom, width: line, height: cell.height))
                if cell.rowSpan > 1 { context.fill(CGRect(x: origin.x + cell.x, y: bottom, width: cell.width, height: line)) }
            }
        }
        context.restoreGState()
    }

    /// 单元格文字排在单元格里的 CTFrame（画、点按命中共用）。
    static func cellFrame(_ cell: EPUBTableRow.Cell, textRect: CGRect) -> CTFrame {
        let framesetter = CTFramesetterCreateWithAttributedString(cell.text as CFAttributedString)
        return CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), CGPath(rect: textRect, transform: nil), nil)
    }

    /// 按在表格单元格里的哪个字：本行、第几个单元格、单元格文字里的偏移（长按查词 / 替换用；单元格文字不在正文里）。
    func tableCellIndex(at point: CGPoint) -> (row: EPUBTableRow, cell: Int, index: Int)? {
        guard let page, page.frame == nil, page.fullPageImage == nil else { return nil }
        let rect = part == .contentOnly
            ? CGRect(x: geometry.contentRect.minX, y: 0, width: geometry.contentRect.width, height: geometry.contentRect.height)
            : geometry.contentRect
        let local = CGPoint(x: point.x - rect.minX, y: rect.height - (point.y - rect.minY))
        let key = EPUBAttribute.tableRow.rawValue
        for item in page.lines {
            guard let runs = CTLineGetGlyphRuns(item.line) as? [CTRun] else { continue }
            for run in runs {
                guard let row = (CTRunGetAttributes(run) as NSDictionary)[key] as? EPUBTableRow else { continue }
                let x = item.x + CTLineGetOffsetForStringIndex(item.line, CTRunGetStringRange(run).location, nil)
                let rowTop = rect.height - item.baseline + row.height
                for (index, cell) in row.cells.enumerated() {
                    let cellRect = CGRect(x: x + cell.x, y: rowTop - cell.height, width: cell.width, height: cell.height)
                    guard cellRect.contains(local), cell.text.length > 0 else { continue }
                    let textRect = row.textRect(of: cell, originX: x, rowTop: rowTop)
                    let frame = Self.cellFrame(cell, textRect: textRect)
                    guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return nil }
                    var origins = [CGPoint](repeating: .zero, count: lines.count)
                    CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
                    // 找手指所在的那一行（离基线最近），再取行里的字。
                    let y = local.y - textRect.minY
                    var best = 0
                    var distance = CGFloat.greatestFiniteMagnitude
                    for (lineIndex, line) in lines.enumerated() {
                        var ascent: CGFloat = 0, descent: CGFloat = 0
                        _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                        let middle = origins[lineIndex].y + (ascent - descent) / 2
                        if abs(middle - y) < distance { distance = abs(middle - y); best = lineIndex }
                    }
                    let line = lines[best]
                    let lineX = local.x - textRect.minX - origins[best].x
                    var stringIndex = CTLineGetStringIndexForPosition(line, CGPoint(x: lineX, y: 0))
                    let lineRange = CTLineGetStringRange(line)
                    if stringIndex > lineRange.location, CTLineGetOffsetForStringIndex(line, stringIndex, nil) > lineX { stringIndex -= 1 }
                    stringIndex = min(max(stringIndex, lineRange.location), max(lineRange.location + lineRange.length - 1, 0))
                    return (row, index, min(max(stringIndex, 0), cell.text.length - 1))
                }
            }
        }
        return nil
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
        let attributes = CTRunGetAttributes(run) as NSDictionary
        let ownColor = attributes[kCTForegroundColorAttributeName as String] != nil
        // 书里自带颜色的字：只有朗读高亮（overridesColor）改它的颜色，正则高亮不改。
        let usable = relevant.map { !ownColor || $0.overridesColor }
        func spanIndex(at index: CFIndex) -> Int {
            relevant.indices.last(where: { usable[$0] && NSLocationInRange(index, relevant[$0].range) }) ?? -1
        }
        var start = 0
        var current = spanIndex(at: indices[0])
        for glyph in 1...count {
            let next = glyph < count ? spanIndex(at: indices[glyph]) : -2
            if glyph == count || next != current {
                let range = CFRange(location: start, length: glyph - start)
                if current >= 0, ownColor {
                    // CTRunDraw 总用 run 自己的颜色：按字形自己画，才能换成高亮色。
                    drawGlyphs(of: run, range: range, color: colors[current], context: context)
                } else {
                    context.setFillColor(current >= 0 ? colors[current] : themeColor)
                    CTRunDraw(run, context, range)
                }
                start = glyph
                current = next
            }
        }
    }

    /// 用指定颜色画 run 里的一段字形：先把这段字形当作裁剪区域（和 CTRunDraw 同一位置），再整块填充高亮色。
    /// CTRunDraw 总用 run 自己的颜色，按字形自己算位置容易和原来的排版错开，所以借文字裁剪模式换色。
    private func drawGlyphs(of run: CTRun, range: CFRange, color: CGColor, context: CGContext) {
        guard range.length > 0 else { return }
        context.saveGState()
        context.setTextDrawingMode(.clip)
        CTRunDraw(run, context, range)
        context.setTextDrawingMode(.fill)
        context.setFillColor(color)
        context.fill(context.boundingBoxOfClipPath)
        context.restoreGState()
    }

    /// 正则高亮的底色 / 背景图（UIKit 坐标，在文字之前画）。
    private func drawDecorationBackgrounds(_ spans: [EPUBDecorationSpan], lines: [EPUBLaidLine], origin: CGPoint, context: CGContext) {
        for span in spans {
            if let fill = span.fill {
                context.setFillColor(fill.cgColor)
                for item in lines {
                    let part = NSIntersectionRange(item.range, span.range)
                    guard part.length > 0, let box = Self.box(of: part, in: item) else { continue }
                    context.fill(box.offsetBy(dx: origin.x, dy: origin.y))
                }
            }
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
        func stroke(from x0: CGFloat, to x1: CGFloat, y: CGFloat, color: UIColor, dashed: Bool, width: CGFloat = 0.8) {
            guard x1 - x0 > 0.5 else { return }
            context.setFillColor(color.cgColor)
            if dashed {
                var x = x0
                while x < x1 {
                    context.fill(CGRect(x: x, y: y, width: min(3, x1 - x), height: width))
                    x += 5
                }
            } else {
                context.fill(CGRect(x: x0, y: y, width: x1 - x0, height: width))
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
                    if span.wavy {
                        Self.strokeDecoration(from: box.minX, to: box.maxX, y: baselineY - max(item.descent * 0.6, 2), color: color.cgColor,
                                              style: 4, downward: true, context: context)
                    } else {
                        stroke(from: box.minX, to: box.maxX, y: baselineY - max(item.descent * 0.55, 1.5) - (span.underlineWidth - 0.8),
                               color: color, dashed: span.dashed, width: span.underlineWidth)
                    }
                }
                if let color = span.strike {
                    if span.wavy {
                        Self.strokeDecoration(from: box.minX, to: box.maxX, y: baselineY + item.ascent * 0.32, color: color.cgColor,
                                              style: 4, downward: false, context: context)
                    } else {
                        stroke(from: box.minX, to: box.maxX, y: baselineY + item.ascent * 0.32, color: color, dashed: span.dashed)
                    }
                }
            }
        }
    }

    /// 竖排：CTFrame 整页绘制；朗读高亮、正则高亮（文字颜色、底色、下划线 / 删除线、波浪线）、
    /// 书里的行内底色和删除线、文字底线都按竖排的列位置另外画（列从上往下，下划线画在字的右边）。
    private func drawFrame(_ frame: CTFrame, at origin: CGPoint, height: CGFloat, context: CGContext) {
        let frameRange = CTFrameGetStringRange(frame)
        let pageRange = NSRange(location: frameRange.location, length: max(frameRange.length, 0))
        let spans = spansWithSpeechHighlight(decorations.filter { NSIntersectionRange($0.range, pageRange).length > 0 }, in: pageRange)
        let themeColor = appearance.text.cgColor
        // CoreText 坐标的框换成 UIKit 坐标（底色、背景图按 UIKit 方向画）。
        func uikit(_ rect: CGRect) -> CGRect {
            CGRect(x: origin.x + rect.minX, y: origin.y + height - rect.maxY, width: rect.width, height: rect.height)
        }
        if let string = layout?.content.attributedString, NSMaxRange(pageRange) <= string.length {
            string.enumerateAttribute(EPUBAttribute.background, in: pageRange, options: []) { value, range, _ in
                guard let value else { return }
                context.setFillColor(value as! CGColor)
                for box in Self.verticalBoxes(of: range, in: frame) { context.fill(uikit(box)) }
            }
        }
        for span in spans {
            if let fill = span.fill {
                context.setFillColor(fill.cgColor)
                for box in Self.verticalBoxes(of: span.range, in: frame) { context.fill(uikit(box)) }
            }
            guard let drawing = span.drawing, drawing.drawsBackground else { continue }
            for box in Self.verticalBoxes(of: span.range, in: frame) { drawing.drawBackground(in: uikit(box), context: context) }
        }
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y + height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.setFillColor(themeColor)
        context.setStrokeColor(themeColor)
        // 正则高亮的文字颜色：用加了颜色的文字重新排同一页（颜色不改变排版，行和列完全一样）。
        let drawn = spans.contains(where: { $0.color != nil }) ? (coloredFrame(for: frame, spans: spans) ?? frame) : frame
        CTFrameDraw(drawn, context)
        func stroke(_ box: CGRect, at x: CGFloat, color: CGColor, style: Int) {
            // 竖排的线是竖线：在 (x, box.minY…box.maxY) 画。波浪线按旋转后的坐标画。
            if style == 4 {
                context.saveGState()
                context.translateBy(x: x, y: box.maxY)
                context.rotate(by: -.pi / 2)
                Self.strokeDecoration(from: 0, to: box.height, y: 0, color: color, style: 4, downward: true, context: context)
                context.restoreGState()
                return
            }
            context.setFillColor(color)
            if style == 3 || style == 2 {
                var y = box.minY
                while y < box.maxY {
                    context.fill(CGRect(x: x, y: y, width: 0.9, height: min(style == 2 ? 1.2 : 3.5, box.maxY - y)))
                    y += style == 2 ? 2.6 : 5.5
                }
            } else {
                context.fill(CGRect(x: x, y: box.minY, width: 0.8, height: box.height))
            }
        }
        if let string = layout?.content.attributedString, NSMaxRange(pageRange) <= string.length {
            string.enumerateAttribute(EPUBAttribute.strike, in: pageRange, options: []) { value, range, _ in
                guard value != nil else { return }
                let color = (string.attribute(Self.foregroundKey, at: range.location, effectiveRange: nil)).map { $0 as! CGColor } ?? themeColor
                for box in Self.verticalBoxes(of: range, in: frame) { stroke(box, at: box.midX - 0.4, color: color, style: 0) }
            }
        }
        for span in spans {
            for box in Self.verticalBoxes(of: span.range, in: frame) {
                if let color = span.underline {
                    stroke(box, at: box.maxX + 1.5, color: color.cgColor, style: span.wavy ? 4 : (span.dashed ? 3 : 0))
                }
                if let color = span.strike {
                    stroke(box, at: box.midX - 0.4, color: color.cgColor, style: span.wavy ? 4 : (span.dashed ? 3 : 0))
                }
            }
        }
        if appearance.underlineMode != 0, let lines = CTFrameGetLines(frame) as? [CTLine] {
            // 文字底线：竖排画在每一列的左边。
            let color = appearance.text.withAlphaComponent(0.45).cgColor
            for line in lines {
                let range = CTLineGetStringRange(line)
                guard range.length > 0 else { continue }
                for box in Self.verticalBoxes(of: NSRange(location: range.location, length: range.length), in: frame) {
                    stroke(box, at: box.minX - 1.5, color: color, style: appearance.underlineMode == 2 ? 3 : 0)
                }
            }
        }
        context.setFillColor(themeColor)
        drawImages(Self.imageRuns(in: frame), context: context)
        context.restoreGState()
    }

    /// 竖排一段文字在每一列里的框（CoreText 坐标，原点在正文区左下角）：
    /// 直排的字以列的基线为中线，宽度是字的上伸 + 下伸；沿列往下按字的偏移量。
    static func verticalBoxes(of range: NSRange, in frame: CTFrame) -> [CGRect] {
        guard range.length > 0, let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return [] }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        var boxes: [CGRect] = []
        for (index, line) in lines.enumerated() {
            let lineRange = CTLineGetStringRange(line)
            let part = NSIntersectionRange(NSRange(location: lineRange.location, length: lineRange.length), range)
            guard part.length > 0 else { continue }
            let o0 = CTLineGetOffsetForStringIndex(line, part.location, nil)
            var o1 = CTLineGetOffsetForStringIndex(line, NSMaxRange(part), nil)
            if NSMaxRange(part) >= lineRange.location + lineRange.length {
                var ascent: CGFloat = 0, descent: CGFloat = 0
                let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil)) - CGFloat(CTLineGetTrailingWhitespaceWidth(line))
                o1 = max(o1, width)
            }
            guard abs(o1 - o0) > 0.5 else { continue }
            var ascent: CGFloat = 0, descent: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let half = max((ascent + descent) / 2, 2)
            let origin = origins[index]
            boxes.append(CGRect(x: origin.x - half, y: origin.y - max(o0, o1), width: half * 2, height: abs(o1 - o0)))
        }
        return boxes
    }

    static let foregroundKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
    static let foregroundFromContextKey = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)

    /// 竖排：给正则高亮的文字加上颜色后重新排同一页的 CTFrame（同一章同一组高亮只建一次 framesetter）。
    private static var coloredFramesetters: [(key: String, framesetter: CTFramesetter)] = []

    private func coloredFrame(for frame: CTFrame, spans: [EPUBDecorationSpan]) -> CTFrame? {
        guard let layout else { return nil }
        let speech = spans.filter(\.overridesColor)
        let speechKey = speech.map { "\($0.range.location),\($0.range.length),\($0.color?.hash ?? 0)" }.joined(separator: ";")
        let key = "\(ObjectIdentifier(layout.content).hashValue)|\(decorations.count)|\(decorations.first?.range.location ?? -1)|\(appearance.text.description)|\(speechKey)"
        var framesetter = Self.coloredFramesetters.first(where: { $0.key == key })?.framesetter
        if framesetter == nil {
            let string = NSMutableAttributedString(attributedString: layout.content.attributedString)
            for span in decorations + speech {
                guard let color = span.color, NSMaxRange(span.range) <= string.length else { continue }
                // 书里自带颜色的字保持原色（和横排一样只给使用主题颜色的字上色）；朗读高亮连它们一起改。
                string.enumerateAttribute(Self.foregroundKey, in: span.range, options: []) { value, part, _ in
                    guard value == nil || span.overridesColor else { return }
                    string.removeAttribute(Self.foregroundFromContextKey, range: part)
                    string.addAttribute(Self.foregroundKey, value: color.cgColor, range: part)
                }
            }
            let created = CTFramesetterCreateWithAttributedString(string as CFAttributedString)
            Self.coloredFramesetters.append((key, created))
            if Self.coloredFramesetters.count > 3 { Self.coloredFramesetters.removeFirst() }
            framesetter = created
        }
        guard let framesetter else { return nil }
        let range = CTFrameGetStringRange(frame)
        let path = CTFrameGetPath(frame)
        let attributes = [kCTFrameProgressionAttributeName: NSNumber(value: CTFrameProgression.rightToLeft.rawValue)] as CFDictionary
        return CTFramesetterCreateFrame(framesetter, range, path, attributes)
    }

    private func drawImages(_ items: [(EPUBImageRun, CGRect)], context: CGContext) {
        let scale = window?.screen.scale ?? UIScreen.main.scale
        for (run, rect) in items where !run.fullPage {
            let maxPixel = Int(max(rect.width, rect.height) * scale)
            guard let image = Self.cgImage(for: run, publication: publication, maxPixel: max(maxPixel, 32)) else { continue }
            // CoreText 坐标（y 向上）里直接画 CGImage 正好是正的。
            context.interpolationQuality = .high
            context.draw(image, in: rect)
        }
    }

    /// 图片文件或正文里的 <svg>（没有 publication 时，<svg> 直接画）。
    static func cgImage(for run: EPUBImageRun, publication: EPUBPublication?, maxPixel: Int) -> CGImage? {
        if let publication { return publication.image(for: run, maxPixel: maxPixel) }
        return run.svgSource.flatMap { EPUBSVGRenderer.render($0, maxPixel: maxPixel) }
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
        if let stringIndex = Self.verticalIndex(at: local, in: frame) {
            for candidate in [stringIndex, stringIndex - 1] where candidate >= 0 && candidate < string.length {
                if let link = string.attribute(EPUBAttribute.link, at: candidate, effectiveRange: nil) as? EPUBLinkTarget {
                    return Hit(link: link, image: nil)
                }
            }
        }
        return Hit()
    }

    /// 竖排：点落在哪一列、列里第几个字（CoreText 坐标）。列以基线为中线，沿列往下数偏移。
    static func verticalIndex(at local: CGPoint, in frame: CTFrame) -> Int? {
        guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return nil }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        for (index, line) in lines.enumerated() {
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let length = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            let origin = origins[index]
            let half = max((ascent + descent) / 2, 4)
            let box = CGRect(x: origin.x - half - 4, y: origin.y - length - 4, width: half * 2 + 8, height: length + 8)
            guard box.contains(local) else { continue }
            return CTLineGetStringIndexForPosition(line, CGPoint(x: origin.y - local.y, y: 0))
        }
        return nil
    }

    // MARK: - 选字

    /// 正文区在页面上的位置（和 characterIndex / hit 同一套换算）。
    private var textRect: CGRect {
        part == .contentOnly
            ? CGRect(x: geometry.contentRect.minX, y: 0, width: geometry.contentRect.width, height: geometry.contentRect.height)
            : geometry.contentRect
    }

    /// 本页能选字吗（横排正文；竖排、整页图片不支持）。
    var supportsSelection: Bool {
        guard let page, page.fullPageImage == nil, page.frame == nil else { return false }
        return !page.lines.isEmpty
    }

    /// 一段文字在本页上每一行的框（页面坐标）：高度就是这一行字的上沿到下沿，正好包住文字。
    func selectionRects(for range: NSRange) -> [CGRect] {
        guard supportsSelection, let page else { return [] }
        let rect = textRect
        var result: [CGRect] = []
        for item in page.lines {
            let part = NSIntersectionRange(item.range, range)
            guard part.length > 0, let box = Self.box(of: part, in: item) else { continue }
            result.append(box.offsetBy(dx: rect.minX, dy: rect.minY))
        }
        return result
    }

    /// 本页正文的文字范围（选字只在本页里选）。
    var selectableRange: NSRange? {
        guard supportsSelection, let page, let first = page.lines.first, let last = page.lines.last else { return nil }
        var end = NSMaxRange(last.range)
        if let text = layout?.content.text as NSString?, end > first.range.location, end <= text.length,
           text.character(at: end - 1) == 0x0A { end -= 1 }
        return NSRange(location: first.range.location, length: max(end - first.range.location, 0))
    }

    /// 拖动选择柄：离这个点最近的一行里、最近的字间位置（本章文字偏移）。
    func caretIndex(near point: CGPoint) -> Int? {
        guard supportsSelection, let page else { return nil }
        let rect = textRect
        let localY = point.y - rect.minY
        var best: EPUBLaidLine?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for item in page.lines where item.range.length > 0 {
            let top = item.baseline - item.ascent
            let bottom = item.baseline + item.descent
            let distance = localY < top ? top - localY : (localY > bottom ? localY - bottom : 0)
            if distance < bestDistance { bestDistance = distance; best = item }
        }
        guard let item = best else { return nil }
        let index = CTLineGetStringIndexForPosition(item.line, CGPoint(x: point.x - rect.minX - item.x, y: 0))
        guard index != kCFNotFound else { return nil }
        var upper = NSMaxRange(item.range)
        if let text = layout?.content.text as NSString?, upper > item.range.location, upper <= text.length,
           [0x0A, 0x2028].contains(text.character(at: upper - 1)) { upper -= 1 }
        return min(max(index, item.range.location), upper)
    }

    /// 页面坐标上的点按在哪个字上（长按替换用）：本章文字里的偏移；没按在字上返回 nil。
    func characterIndex(at point: CGPoint) -> Int? {
        guard let page, page.fullPageImage == nil, let layout else { return nil }
        let rect = part == .contentOnly
            ? CGRect(x: geometry.contentRect.minX, y: 0, width: geometry.contentRect.width, height: geometry.contentRect.height)
            : geometry.contentRect
        let local = CGPoint(x: point.x - rect.minX, y: rect.height - (point.y - rect.minY))
        let length = layout.content.length
        if let frame = page.frame {
            guard let index = Self.verticalIndex(at: local, in: frame) else { return nil }
            return min(max(index, 0), max(length - 1, 0))
        }
        for item in page.lines {
            let baselineY = rect.height - item.baseline
            let box = CGRect(x: item.x - 4, y: baselineY - item.descent - 4, width: item.width + 8, height: item.ascent + item.descent + 8)
            guard box.contains(local), item.range.length > 0 else { continue }
            var index = CTLineGetStringIndexForPosition(item.line, CGPoint(x: local.x - item.x, y: 0))
            // 取手指下面的那个字（光标位置在字的右半边时往前退一个）。
            if index > item.range.location, CTLineGetOffsetForStringIndex(item.line, index, nil) > local.x - item.x { index -= 1 }
            return min(max(index, item.range.location), NSMaxRange(item.range) - 1)
        }
        return nil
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
/// 用同一套 ReaderHighlighter 在纯文字上跑一遍，再把结果（文字颜色、渐变文字、底色 / 背景图、下划线、删除线、波浪线）换成引擎能画的范围。
/// 字体、字号、字重类的规则由 EPUBHighlightFontTransform 在分页前改好（分页按新字号算）。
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
            if let wavy = drawing?.wavyUnderline, span.underline == nil {
                span.underline = wavy
                span.wavy = true
            }
            if let wavy = drawing?.wavyStrike, span.strike == nil {
                span.strike = wavy
                span.wavy = true
            }
            span.gradient = drawing?.textGradient
            spans.append(span)
        }
        return spans
    }
}

/// EPUB 的替换净化 / 繁简转换 / 编辑正文处理器缓存：规则和设置不变时复用同一个（正则只编译一次，排版缓存也能继续用）。
@MainActor
enum EPUBTextTransformCache {
    private static var lastKey = ""
    private static var lastValue: EPUBTextTransformer?

    static func transformer(book: Book, rules: [ReplaceRule], converter: Int, editRevision: Int = 0) -> EPUBTextTransformer? {
        var key = "\(book.name)|\(book.origin)|\(converter)|\(editRevision)|\(book.bookUrl)"
        for rule in rules where rule.isEnabled && rule.scopeContent {
            key += "|\(rule.id):\(rule.sortOrder):\(rule.isRegex):\(rule.pattern)=>\(rule.replacement)@\(rule.scope ?? "")!\(rule.excludeScope ?? "")"
        }
        if key == lastKey { return lastValue }
        lastKey = key
        let edits = EPUBEditStore.edits(bookUrl: book.bookUrl)
        lastValue = ContentSanitizer.epubTextTransformer(book: book, rules: rules, converter: converter,
                                                         edits: edits, editsKey: "\(editRevision)")
        return lastValue
    }
}

/// 「编辑正文」在 EPUB 里的改动：不改书的文件，按 spine 文件记下每次保存的改动（覆盖层），排版时套用；
/// 存在 Application Support/Legado/EPUBEdits/<书的键>.json，可以按章恢复原文。
@MainActor
enum EPUBEditStore {
    static let revisionKey = "epubEditRevision"
    private static var cache: [String: [String: [[EPUBTextEdit]]]] = [:]

    private static func file(bookUrl: String) -> URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/EPUBEdits", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(EPUBInlineContent.key(bookUrl) + ".json")
    }

    static func edits(bookUrl: String) -> [String: [[EPUBTextEdit]]] {
        if let cached = cache[bookUrl] { return cached }
        let value = (try? Data(contentsOf: file(bookUrl: bookUrl)))
            .flatMap { try? JSONDecoder().decode([String: [[EPUBTextEdit]]].self, from: $0) } ?? [:]
        cache[bookUrl] = value
        return value
    }

    static func hasEdits(bookUrl: String, path: String) -> Bool {
        !(edits(bookUrl: bookUrl)[path] ?? []).isEmpty
    }

    /// 记下一次保存的改动（坐标是保存前显示的文字）。
    static func append(_ group: [EPUBTextEdit], bookUrl: String, path: String) {
        guard !group.isEmpty else { return }
        var all = edits(bookUrl: bookUrl)
        all[path, default: []].append(group)
        save(all, bookUrl: bookUrl)
    }

    /// 本章恢复原文。
    static func clear(bookUrl: String, path: String) {
        var all = edits(bookUrl: bookUrl)
        guard all.removeValue(forKey: path) != nil else { return }
        save(all, bookUrl: bookUrl)
    }

    private static func save(_ all: [String: [[EPUBTextEdit]]], bookUrl: String) {
        cache[bookUrl] = all
        if all.isEmpty {
            try? FileManager.default.removeItem(at: file(bookUrl: bookUrl))
        } else if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: file(bookUrl: bookUrl), options: .atomic)
        }
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: revisionKey) &+ 1, forKey: revisionKey)
    }
}

/// 正则高亮规则里的字体 / 字号 / 字重用在 EPUB 上：在分页之前改掉匹配文字的字体，分页按新字号算，
/// 不会出现字变大后挤出页面或行距不对的情况（文字本身不变，阅读位置不受影响）。
@MainActor
enum EPUBHighlightFontTransform {
    private static var lastKey = ""
    private static var lastValue: EPUBAttributeTransformer?

    /// 只按 NSRegularExpression 跑正则（线程安全），可以在后台排版线程里用。
    private final class Compiled: @unchecked Sendable {
        let items: [(rule: ReaderHighlightRule, expression: NSRegularExpression)]
        init(_ items: [(rule: ReaderHighlightRule, expression: NSRegularExpression)]) { self.items = items }
    }

    static func make(store: ReaderHighlightStore = .shared) -> EPUBAttributeTransformer? {
        let rules = store.enabled ? store.rules.filter { $0.enabled && ($0.fontName != nil || $0.fontSize != nil || $0.fontWeight != nil) } : []
        let key = rules.map { "\($0.id):\($0.pattern):\($0.fontName ?? ""):\($0.fontSize ?? 0):\($0.fontWeight ?? 0):\($0.noCrossParagraph)" }
            .joined(separator: "|")
        if key == lastKey { return lastValue }
        lastKey = key
        let compiled = Compiled(rules.compactMap { rule in
            (try? NSRegularExpression(pattern: rule.pattern)).map { (rule: rule, expression: $0) }
        })
        guard !compiled.items.isEmpty else {
            lastValue = nil
            return nil
        }
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        lastValue = EPUBAttributeTransformer(key: "hf|" + key) { string in
            let text = string.string
            let ns = text as NSString
            let full = NSRange(location: 0, length: ns.length)
            for (rule, expression) in compiled.items {
                for match in expression.matches(in: text, range: full).prefix(20_000) where match.range.length > 0 {
                    var target = match.range
                    if rule.noCrossParagraph {
                        let lineBreak = ns.rangeOfCharacter(from: .newlines, options: [], range: target)
                        if lineBreak.location != NSNotFound { target.length = lineBreak.location - target.location }
                    }
                    guard target.length > 0 else { continue }
                    string.enumerateAttributes(in: target, options: []) { attributes, part, _ in
                        guard attributes[EPUBAttribute.image] == nil, attributes[EPUBAttribute.tableRow] == nil,
                              let value = attributes[fontKey] else { return }
                        let base = unsafeBitCast(value as AnyObject, to: UIFont.self)
                        let font = ReaderHighlighter.font(for: rule, base: base)
                        string.addAttribute(fontKey, value: font as CTFont, range: part)
                    }
                }
            }
        }
        return lastValue
    }
}

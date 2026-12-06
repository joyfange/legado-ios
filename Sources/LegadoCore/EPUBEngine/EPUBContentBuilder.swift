import CoreGraphics
import CoreText
import Foundation
import SwiftSoup

/// 排版设置（字号、字体、行距、段距、字距、缩进、页面大小、竖排）。
/// 注意：同一章节在任何设置下生成的文字（attributedString.string）完全相同，
/// 所以「章节 + 字符偏移」在换字号、换字体、换边距后仍然指向同一个字，阅读位置稳定。
public struct EPUBTypesetting: Sendable, Hashable {
    public var fontSize: Double
    /// 已注册字体的 PostScript 名；nil 用系统字体。
    public var fontName: String?
    public var boldText: Bool
    /// 行与行之间额外的间距（pt）。
    public var lineSpacing: Double
    /// 段落之后的间距（pt）。
    public var paragraphSpacing: Double
    /// 字距（字号的倍数）。
    public var letterSpacing: Double
    /// 段首缩进（字数）。
    public var indentEm: Double
    /// 保留书里的对齐、缩进、边距、颜色。
    public var publisherStyles: Bool
    /// 竖排（从右往左一列一列）。
    public var vertical: Bool
    /// 正文区（不含页眉页脚和边距）的大小。
    public var pageWidth: Double
    public var pageHeight: Double
    /// 书里没写对齐方式的正文段落用的对齐：0 左对齐、1 两端对齐、2 居中（阅读设置「排版 › 对齐方式」）。
    public var textAlignment: Int = 1
    /// 细体（阅读设置「字重 › 细体」）。
    public var lightText: Bool = false
    /// 替换净化 + 繁简转换：逐个文字节点处理（换了规则才会改变文字，所以作为排版设置的一部分参与缓存比较）。
    public var textTransform: EPUBTextTransformer?

    public init(fontSize: Double = 18, fontName: String? = nil, boldText: Bool = false, lineSpacing: Double = 10,
                paragraphSpacing: Double = 4, letterSpacing: Double = 0, indentEm: Double = 2,
                publisherStyles: Bool = true, vertical: Bool = false, pageWidth: Double = 360, pageHeight: Double = 640,
                textAlignment: Int = 1, lightText: Bool = false, textTransform: EPUBTextTransformer? = nil) {
        self.fontSize = fontSize
        self.fontName = fontName
        self.boldText = boldText
        self.lineSpacing = lineSpacing
        self.paragraphSpacing = paragraphSpacing
        self.letterSpacing = letterSpacing
        self.indentEm = indentEm
        self.publisherStyles = publisherStyles
        self.vertical = vertical
        self.pageWidth = pageWidth
        self.pageHeight = pageHeight
        self.textAlignment = textAlignment
        self.lightText = lightText
        self.textTransform = textTransform
    }
}

/// 作用在 EPUB 文字上的文本处理（替换净化规则、繁简转换）。
/// 引擎在把 XHTML 的每个文字节点放进排版前调用；`key` 描述规则内容，用来判断排版缓存是否还能用。
public final class EPUBTextTransformer: @unchecked Sendable, Hashable {
    public let key: String
    private let transform: @Sendable (String) -> String

    public init(key: String, transform: @escaping @Sendable (String) -> String) {
        self.key = key
        self.transform = transform
    }

    public func apply(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        return transform(text)
    }

    public static func == (lhs: EPUBTextTransformer, rhs: EPUBTextTransformer) -> Bool { lhs.key == rhs.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

/// 正文里的图片（占位字符 U+FFFC 上的属性）。
public final class EPUBImageRun: NSObject, @unchecked Sendable {
    public let path: String
    /// 显示大小（pt）。
    public let size: CGSize
    /// 只有一张图的页面（封面、插图页）：单独占一页，按整页大小等比显示。
    public let fullPage: Bool
    /// 整页图片铺满整个屏幕（CSS background-size: cover 的卷首图）；否则按整页等比完整显示。
    public let fill: Bool
    public let alt: String

    init(path: String, size: CGSize, fullPage: Bool, fill: Bool = false, alt: String) {
        self.path = path
        self.size = size
        self.fullPage = fullPage
        self.fill = fill
        self.alt = alt
    }
}

/// 正文里的链接。
public final class EPUBLinkTarget: NSObject, @unchecked Sendable {
    public let path: String?
    public let fragment: String?
    public let external: String?
    /// 标了 epub:type="noteref" 的注释链接。
    public let isNoteRef: Bool

    init(path: String?, fragment: String?, external: String?, isNoteRef: Bool) {
        self.path = path
        self.fragment = fragment
        self.external = external
        self.isNoteRef = isNoteRef
    }
}

public enum EPUBAttribute {
    public static var image: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBImage") }
    public static var link: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBLink") }
    /// 标题段落（分页时不让标题单独留在页底）。
    public static var heading: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBHeading") }
    /// 书里 CSS 的 text-decoration: line-through（CGColor 为 nil 时用文字颜色）。
    public static var strike: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBStrike") }
    /// 书里 CSS 给行内文字的 background-color（CGColor）。
    public static var background: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBBackground") }
    static var font: NSAttributedString.Key { NSAttributedString.Key(kCTFontAttributeName as String) }
    static var foregroundFromContext: NSAttributedString.Key { NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String) }
    static var foreground: NSAttributedString.Key { NSAttributedString.Key(kCTForegroundColorAttributeName as String) }
    static var paragraph: NSAttributedString.Key { NSAttributedString.Key(kCTParagraphStyleAttributeName as String) }
    static var kern: NSAttributedString.Key { NSAttributedString.Key(kCTKernAttributeName as String) }
    static var underline: NSAttributedString.Key { NSAttributedString.Key(kCTUnderlineStyleAttributeName as String) }
    static var superscript: NSAttributedString.Key { NSAttributedString.Key(kCTSuperscriptAttributeName as String) }
    static var runDelegate: NSAttributedString.Key { NSAttributedString.Key(kCTRunDelegateAttributeName as String) }
    static var verticalForms: NSAttributedString.Key { NSAttributedString.Key(kCTVerticalFormsAttributeName as String) }
    static var ruby: NSAttributedString.Key { NSAttributedString.Key(kCTRubyAnnotationAttributeName as String) }
}

/// 一个 spine 文件转换后的内容。
public final class EPUBChapterContent: @unchecked Sendable {
    public let spineIndex: Int
    public let path: String
    public let attributedString: NSAttributedString
    /// id / name 锚点 → 字符偏移（UTF-16）。
    public let anchors: [String: Int]
    /// 必须从新页开始的位置（page-break-before、整页图片）。
    public let breaks: [Int]
    public let title: String

    init(spineIndex: Int, path: String, attributedString: NSAttributedString, anchors: [String: Int], breaks: [Int], title: String) {
        self.spineIndex = spineIndex
        self.path = path
        self.attributedString = attributedString
        self.anchors = anchors
        self.breaks = breaks
        self.title = title
    }

    public var text: String { attributedString.string }
    public var length: Int { attributedString.length }
}

/// 自研 EPUB 引擎（第 2 层）：XHTML + CSS 子集 → NSAttributedString（CoreText 属性）。
public enum EPUBContentBuilder {
    public static func build(publication: EPUBPublication, spineIndex: Int, typesetting: EPUBTypesetting) throws -> EPUBChapterContent {
        guard publication.spine.indices.contains(spineIndex) else { throw EPUBError.invalidChapter }
        let path = publication.spine[spineIndex].path
        let html = try publication.text(at: path)
        return build(html: html, path: path, spineIndex: spineIndex, publication: publication, typesetting: typesetting)
    }

    public static func build(html: String, path: String, spineIndex: Int = 0, publication: EPUBPublication? = nil,
                             typesetting: EPUBTypesetting) -> EPUBChapterContent {
        let builder = Builder(path: path, publication: publication, typesetting: typesetting)
        builder.run(html: html)
        return EPUBChapterContent(spineIndex: spineIndex, path: path, attributedString: builder.result(),
                                  anchors: builder.anchors, breaks: builder.breaks.sorted(), title: builder.title)
    }

    /// 注释链接指向的文字（弹窗显示用）。
    public static func footnoteText(publication: EPUBPublication, path: String, fragment: String) -> String? {
        guard let html = try? publication.text(at: path), let doc = try? SwiftSoup.parse(html),
              let target = (try? doc.getElementById(fragment)) ?? (try? doc.select("[name=\(fragment)]").first()) else { return nil }
        var node: Element = target
        // 「<p><a id="n1" href="#r1">[1]</a>注释内容</p>」：锚点只是开头一个链接，取整段。
        if ["a", "span", "sup"].contains(node.tagName().lowercased()), let parent = node.parent() { node = parent }
        let text = ((try? node.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return String(text.prefix(1_200))
    }

    // MARK: -

    struct Style {
        var scale: Double = 1
        var bold = false
        var italic = false
        var alignment: CTTextAlignment?
        var indentEm: Double?
        var color: CGColor?
        var underline = false
        var strike = false
        var background: CGColor?
        var superscript = 0
        var preformatted = false
        var leftPt: Double = 0
        var rightPt: Double = 0
        /// 书里自带字体（@font-face）的文件路径。
        var fontPath: String?
        /// 包含块的宽度（pt）：子元素的百分比宽度按它算（div 宽 45% 里的 img 宽 100% = 版心的 45%）。
        var containerWidth: Double = 0
    }

    enum Display { case block, inline, none, listItem }

    final class Builder {
        let path: String
        let publication: EPUBPublication?
        let typesetting: EPUBTypesetting
        let output = NSMutableAttributedString()
        var anchors: [String: Int] = [:]
        var breaks: Set<Int> = []
        var title = ""
        var sheet = EPUBStyleSheet()
        /// 第一个外部样式表的路径（背景图 url 相对它解析）。
        var sheetBasePath: String?

        // 段落状态
        private var inParagraph = false
        private var paragraphStart = 0
        private var paragraphStyle = Style()
        private var paragraphKind = ParagraphKind.text
        private var paragraphHasRuby = false
        private var strippedIndent = 0
        private var pendingMargin: Double = 0
        private var lastWasSpace = true
        private var fullPageImage = false
        private var fontCache: [String: CTFont] = [:]
        private var listCounters: [Int] = []

        enum ParagraphKind { case text, heading, image }

        init(path: String, publication: EPUBPublication?, typesetting: EPUBTypesetting) {
            self.path = path
            self.publication = publication
            self.typesetting = typesetting
        }

        var base: Double { max(typesetting.fontSize, 6) }

        /// XHTML 里自闭合的非空元素（<a id="x"/>、<div/>）按 HTML 解析会吞掉后面的内容，先展开成成对标签。
        static func expandSelfClosing(_ html: String) -> String {
            guard html.contains("/>"),
                  let expression = try? NSRegularExpression(
                    pattern: #"<(a|div|span|p|i|b|em|strong|section|h[1-6]|title|td|th|li|ul|ol|sup|sub|font|small|big|u|s|code|blockquote|aside|figure|figcaption|header|footer|article|nav|table|tr|tbody|ruby|rt)(\s[^<>]*?)?\s*/>"#,
                    options: [.caseInsensitive]) else { return html }
            let range = NSRange(location: 0, length: (html as NSString).length)
            return expression.stringByReplacingMatches(in: html, range: range, withTemplate: "<$1$2></$1>")
        }

        func run(html: String) {
            guard let doc = try? SwiftSoup.parse(Self.expandSelfClosing(html)) else {
                appendText(html, style: Style())
                endParagraph()
                return
            }
            if typesetting.publisherStyles {
                // <link rel=stylesheet> 和 <style>，按出现顺序合并。
                if let head = doc.head() {
                    for element in head.children().array() {
                        let tag = element.tagName().lowercased()
                        if tag == "link", ((try? element.attr("rel")) ?? "").lowercased().contains("stylesheet"),
                           let href = try? element.attr("href"), let publication,
                           let ref = EPUBPublication.resolve(href, relativeTo: path) {
                            sheet.append(publication.styleSheet(at: ref.path))
                            if sheetBasePath == nil { sheetBasePath = ref.path }
                        } else if tag == "style" {
                            sheet.append(EPUBStyleSheet.parse(element.data()))
                        }
                    }
                }
                if let body = doc.body() {
                    for element in ((try? body.select("style").array()) ?? []) { sheet.append(EPUBStyleSheet.parse(element.data())) }
                }
            }
            title = ((try? doc.select("h1, h2, h3").first()?.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty { title = ((try? doc.title()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            if let transform = typesetting.textTransform { title = transform.apply(title) }
            guard let body = doc.body() else { return }
            // 只有一张图、没有文字的页面（封面、插图页）按整页显示。
            let text = ((try? body.text()) ?? "").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{00A0}\u{3000}")))
            let imageCount = ((try? body.select("img, image").array()) ?? []).count
            fullPageImage = text.isEmpty && imageCount == 1
            var style = Style()
            style.containerWidth = typesetting.pageWidth
            // 没有文字、只有背景图的页面（卷首图：body { background: url(...) ; background-size: cover }）：整页铺满显示。
            if text.isEmpty && imageCount == 0, let background = backgroundImagePath(body: body) {
                appendImage(EPUBImageRun(path: background.path, size: CGSize(width: typesetting.pageWidth, height: typesetting.pageHeight),
                                         fullPage: true, fill: background.cover, alt: title),
                            ascent: 1, descent: 0, width: 1, style: style, ownParagraph: true)
                return
            }
            visitChildren(of: body, style: style, depth: 0)
            endParagraph()
            if output.length == 0 {
                appendText(title.isEmpty ? " " : title, style: style)
                endParagraph()
            }
            // 去掉结尾多余的换行
            while output.length > 0, output.mutableString.character(at: output.length - 1) == 0x0A {
                output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
            }
            if !typesetting.vertical { EPUBCJKRules.compressPunctuation(in: output, letterSpacing: typesetting.letterSpacing) }
        }

        func result() -> NSAttributedString { output.copy() as? NSAttributedString ?? NSAttributedString() }

        /// body / html / body 下唯一的容器上声明的背景图（书内路径）以及是否 cover 铺满。
        private func backgroundImagePath(body: Element) -> (path: String, cover: Bool)? {
            var candidates: [Element] = [body]
            if let html = body.parent() { candidates.append(html) }
            var node: Element = body
            while node.children().array().count == 1, let only = node.children().array().first {
                candidates.append(only)
                node = only
            }
            for element in candidates {
                let tag = element.tagName().lowercased()
                let declarations = declarations(for: element, tag: tag)
                let value = declarations["background-image"] ?? declarations["background"] ?? ""
                guard let href = EPUBStyleSheet.urls(in: value).first,
                      let ref = (element.hasAttr("style") ? nil : sheetBasePath.flatMap { EPUBPublication.resolve(href, relativeTo: $0) })
                        ?? EPUBPublication.resolve(href, relativeTo: path)
                else { continue }
                guard publication == nil || publication!.contains(ref.path) else { continue }
                let size = (declarations["background-size"] ?? value).lowercased()
                return (ref.path, !size.contains("contain"))
            }
            return nil
        }


        // MARK: DOM 遍历

        private func visitChildren(of element: Element, style: Style, depth: Int) {
            for node in element.getChildNodes() { visit(node, style: style, depth: depth + 1) }
        }

        private func visit(_ node: Node, style: Style, depth: Int) {
            guard depth < 256 else { return }
            if let text = node as? TextNode {
                appendText(text.getWholeText(), style: style)
                return
            }
            guard let element = node as? Element else { return }
            let tag = element.tagName().lowercased()
            if ["head", "script", "style", "title", "noscript", "template", "rp", "rt", "object", "video", "audio", "iframe", "button", "input"].contains(tag) {
                return
            }
            if element.hasAttr("hidden") { return }
            let type = ((try? element.attr("epub:type")) ?? "").lowercased()
            // 脚注 / 尾注块：阅读器里点注释链接时弹出，不放在正文里。
            if tag == "aside", type.contains("note") || type.contains("footnote") { return }
            // 多看式弹出注释（<ol class="duokan-footnote-content"><li class="duokan-footnote-item" id="note1">…）：
            // 注释内容在章末，点正文里的注释链接时弹窗显示，不在正文里重复排一遍（参考 Yuedu-reader 的 FootnoteStore）。
            if Self.isFootnoteContainer(element) { return }

            let declarations = declarations(for: element, tag: tag)
            let display = displayKind(tag: tag, declarations: declarations)
            if display == .none { return }
            var child = style
            apply(declarations, tag: tag, to: &child)

            recordAnchor(element)
            let breakBefore = ["page-break-before", "break-before"].contains { key in
                guard let value = declarations[key]?.lowercased() else { return false }
                return ["always", "page", "left", "right", "recto", "verso"].contains(value)
            }
            let breakAfter = ["page-break-after", "break-after"].contains { key in
                guard let value = declarations[key]?.lowercased() else { return false }
                return ["always", "page", "left", "right", "recto", "verso"].contains(value)
            }

            switch tag {
            case "br":
                ensureParagraph(style: style)
                output.append(NSAttributedString(string: "\u{2028}", attributes: textAttributes(style)))
                lastWasSpace = true
                return
            case "img", "image":
                handleImage(element, tag: tag, style: child, declarations: declarations, displayBlock: display == .block)
                return
            case "svg":
                if let image = ((try? element.select("image, img").first()) ?? nil) {
                    handleImage(image, tag: image.tagName().lowercased(), style: child, declarations: declarations, displayBlock: true)
                }
                return
            case "ruby":
                handleRuby(element, style: child)
                return
            case "hr":
                endParagraph()
                var line = child
                line.alignment = .center
                line.indentEm = 0
                beginParagraph(style: line, kind: .heading)
                output.append(NSAttributedString(string: "\u{2015}\u{2015}\u{2015}", attributes: textAttributes(line)))
                endParagraph()
                return
            default:
                break
            }

            if display == .block || display == .listItem {
                endParagraph()
                pendingMargin = max(pendingMargin, margin(declarations["margin-top"], scale: child.scale))
                if breakBefore, output.length > 0 { breaks.insert(output.length) }
                var blockStyle = child
                if let width = declarations["width"]?.lowercased(), !["img", "image", "svg"].contains(tag) {
                    if width.hasSuffix("%"), let number = Double(width.dropLast()) {
                        blockStyle.containerWidth = max(child.containerWidth * min(max(number, 1), 100) / 100, 8)
                    } else if let em = EPUBCSSLength.em(width, fontSize: base) {
                        let points = em * base * (width.hasSuffix("em") ? child.scale : 1)
                        if points > 8 { blockStyle.containerWidth = min(points, child.containerWidth) }
                    }
                }
                blockStyle.leftPt += margin(declarations["margin-left"], scale: child.scale) + margin(declarations["padding-left"], scale: child.scale)
                blockStyle.rightPt += margin(declarations["margin-right"], scale: child.scale) + margin(declarations["padding-right"], scale: child.scale)
                let isList = tag == "ol" || tag == "ul"
                if isList {
                    listCounters.append(0)
                    blockStyle.leftPt += base * child.scale * 1.2
                }
                if display == .listItem {
                    beginParagraph(style: blockStyle, kind: .text)
                    var marker = "• "
                    if let parentTag = element.parent()?.tagName().lowercased(), parentTag == "ol", !listCounters.isEmpty {
                        listCounters[listCounters.count - 1] += 1
                        marker = "\(listCounters[listCounters.count - 1]). "
                    }
                    output.append(NSAttributedString(string: marker, attributes: textAttributes(blockStyle)))
                    lastWasSpace = true
                }
                let headingLevel = ["h1", "h2", "h3", "h4", "h5", "h6"].firstIndex(of: tag)
                visitBlock(element, style: blockStyle, depth: depth, heading: headingLevel != nil)
                endParagraph()
                if isList { _ = listCounters.popLast() }
                pendingMargin = max(pendingMargin, margin(declarations["margin-bottom"], scale: child.scale))
                if breakAfter { breaks.insert(output.length) }
            } else {
                if tag == "a", let href = try? element.attr("href"), !href.isEmpty {
                    let target = linkTarget(href: href, type: type, element: element)
                    let start = output.length
                    visitChildren(of: element, style: child, depth: depth)
                    if output.length > start {
                        output.addAttribute(EPUBAttribute.link, value: target, range: NSRange(location: start, length: output.length - start))
                    }
                } else {
                    if tag == "td" || tag == "th" {
                        if inParagraph, !lastWasSpace { appendRaw("  ", style: child) }
                    }
                    visitChildren(of: element, style: child, depth: depth)
                }
            }
        }

        /// 多看 / 掌阅式弹出注释的内容块。
        static func isFootnoteContainer(_ element: Element) -> Bool {
            let className = ((try? element.className()) ?? "").lowercased()
            guard !className.isEmpty else { return false }
            return className.contains("duokan-footnote-content") || className.contains("duokan-footnote-item")
                || className.contains("footnote-content") || className.contains("reader-footnote-content")
        }

        private var currentBlockIsHeading = false

        private func visitBlock(_ element: Element, style: Style, depth: Int, heading: Bool) {
            let previous = currentBlockIsHeading
            currentBlockIsHeading = heading
            blockStyleStack.append(style)
            visitChildren(of: element, style: style, depth: depth)
            _ = blockStyleStack.popLast()
            currentBlockIsHeading = previous
        }

        private var blockStyleStack: [Style] = []

        // MARK: 样式

        private func declarations(for element: Element, tag: String) -> [String: String] {
            var result = Self.defaults(tag)
            guard typesetting.publisherStyles else {
                if let inline = try? element.attr("style"), !inline.isEmpty {
                    let parsed = EPUBStyleSheet.parseDeclarations(inline)
                    if parsed["display"]?.lowercased() == "none" { result["display"] = "none" }
                }
                return result
            }
            result.merge(sheet.declarations(for: element)) { _, new in new }
            if let inline = try? element.attr("style"), !inline.isEmpty {
                result.merge(EPUBStyleSheet.parseDeclarations(inline)) { _, new in new }
            }
            if tag == "img" || tag == "image" {
                if let width = try? element.attr("width"), !width.isEmpty, result["width"] == nil {
                    result["width"] = width.hasSuffix("%") ? width : width + "px"
                }
                if let height = try? element.attr("height"), !height.isEmpty, result["height"] == nil {
                    result["height"] = height.hasSuffix("%") ? height : height + "px"
                }
            }
            if let align = try? element.attr("align"), !align.isEmpty, result["text-align"] == nil { result["text-align"] = align }
            return result
        }

        static func defaults(_ tag: String) -> [String: String] {
            switch tag {
            case "h1": return ["font-size": "1.5em", "font-weight": "bold", "margin-top": "0.6em", "margin-bottom": "0.6em", "text-align": "center"]
            case "h2": return ["font-size": "1.32em", "font-weight": "bold", "margin-top": "0.6em", "margin-bottom": "0.5em", "text-align": "center"]
            case "h3": return ["font-size": "1.17em", "font-weight": "bold", "margin-top": "0.5em", "margin-bottom": "0.4em"]
            case "h4": return ["font-size": "1.05em", "font-weight": "bold", "margin-top": "0.4em", "margin-bottom": "0.3em"]
            case "h5", "h6": return ["font-weight": "bold", "margin-top": "0.3em", "margin-bottom": "0.3em"]
            case "b", "strong", "th": return ["font-weight": "bold"]
            case "i", "em", "cite", "var", "dfn": return ["font-style": "italic"]
            case "u", "ins": return ["text-decoration": "underline"]
            case "sup": return ["vertical-align": "super", "font-size": "0.75em"]
            case "sub": return ["vertical-align": "sub", "font-size": "0.75em"]
            case "small": return ["font-size": "0.85em"]
            case "big": return ["font-size": "1.17em"]
            case "center": return ["text-align": "center"]
            case "blockquote": return ["margin-left": "1.5em", "margin-right": "1em", "margin-top": "0.5em", "margin-bottom": "0.5em"]
            case "pre": return ["white-space": "pre"]
            case "figcaption", "caption": return ["text-align": "center", "font-size": "0.9em"]
            case "dd": return ["margin-left": "2em"]
            default: return [:]
            }
        }

        private static let blockTags: Set<String> = [
            "p", "div", "section", "article", "header", "footer", "aside", "nav", "main", "figure", "figcaption",
            "blockquote", "pre", "ul", "ol", "dl", "dt", "dd", "h1", "h2", "h3", "h4", "h5", "h6", "table", "tbody",
            "thead", "tfoot", "tr", "caption", "address", "center", "body", "html", "details", "summary", "hgroup", "hr"
        ]

        private func displayKind(tag: String, declarations: [String: String]) -> Display {
            if let display = declarations["display"]?.lowercased() {
                if display == "none" { return .none }
                if display == "list-item" { return .listItem }
                if display.hasPrefix("block") || display == "flex" || display == "table" || display == "table-row" { return .block }
                if display.hasPrefix("inline") || display == "table-cell" {
                    return tag == "li" ? .listItem : (Self.blockTags.contains(tag) && tag != "td" ? .block : .inline)
                }
            }
            if tag == "li" { return .listItem }
            return Self.blockTags.contains(tag) ? .block : .inline
        }

        private func apply(_ declarations: [String: String], tag: String, to style: inout Style) {
            if let size = declarations["font-size"]?.lowercased() {
                let keywords: [String: Double] = ["xx-small": 0.6, "x-small": 0.75, "small": 0.89, "medium": 1, "large": 1.2,
                                                  "x-large": 1.5, "xx-large": 2, "smaller": 0.83, "larger": 1.2]
                if let keyword = keywords[size] {
                    style.scale = ["smaller", "larger"].contains(size) ? style.scale * keyword : keyword
                } else if size.hasSuffix("rem") {
                    if let value = Double(size.dropLast(3)) { style.scale = value }
                } else if size.hasSuffix("px") || size.hasSuffix("pt") {
                    if let value = Double(size.dropLast(2)) { style.scale = value / (size.hasSuffix("pt") ? 12 : 16) }
                } else if let factor = EPUBCSSLength.em(size, fontSize: base) {
                    style.scale *= factor
                }
                style.scale = min(max(style.scale, 0.5), 3)
            }
            if let weight = declarations["font-weight"]?.lowercased() {
                if weight == "bold" || weight == "bolder" || (Int(weight) ?? 400) >= 600 { style.bold = true }
                if weight == "normal" || weight == "lighter" || (Int(weight) ?? 700) < 600 { style.bold = false }
            }
            if let italic = declarations["font-style"]?.lowercased() {
                style.italic = italic == "italic" || italic == "oblique"
            }
            if let align = declarations["text-align"]?.lowercased() {
                switch align {
                case "center", "middle": style.alignment = .center
                case "right", "end": style.alignment = .right
                case "left", "start": style.alignment = .left
                case "justify": style.alignment = .justified
                default: break
                }
            }
            if typesetting.publisherStyles, let indent = declarations["text-indent"] {
                let width = typesetting.pageWidth / (base * style.scale)
                if let value = EPUBCSSLength.em(indent, fontSize: base, percentBase: width) { style.indentEm = max(value, 0) }
            }
            if typesetting.publisherStyles, let color = declarations["color"] {
                // 无法识别的颜色值（如漏了 # 的 ffab18）保持继承；接近黑白的颜色交给主题。
                if let parsed = Self.color(color) {
                    style.color = parsed
                } else if Self.isNeutralColor(color) {
                    style.color = nil
                }
            }
            if typesetting.publisherStyles, let family = declarations["font-family"] {
                // 只用书里自带的字体文件；系统字体名（宋体、DK-SONGTI…）交给用户选的阅读字体。
                style.fontPath = sheet.embeddedFonts(for: family).lazy
                    .flatMap { $0.sources }
                    .first { path in self.publication.map { $0.contains(path) && $0.fontDescriptor(at: path) != nil } ?? false }
            }
            if let decoration = declarations["text-decoration"]?.lowercased() ?? declarations["text-decoration-line"]?.lowercased() {
                style.underline = decoration.contains("underline")
                style.strike = decoration.contains("line-through")
            }
            if typesetting.publisherStyles, !Self.blockTags.contains(tag),
               let value = declarations["background-color"] ?? declarations["background"].flatMap({ $0.contains("url(") ? nil : $0 }) {
                // 行内文字的底色（着重、批注）：接近黑白的底色交给主题，不画。
                style.background = Self.color(value.split(separator: " ").first.map(String.init) ?? value)
            }
            if let vertical = declarations["vertical-align"]?.lowercased() {
                style.superscript = vertical == "super" || vertical == "top" ? 1 : (vertical == "sub" || vertical == "bottom" ? -1 : 0)
            }
            if let white = declarations["white-space"]?.lowercased() {
                style.preformatted = white.hasPrefix("pre")
            }
        }

        /// CSS 颜色。接近黑色 / 白色的颜色不用（交给主题的文字颜色，夜间主题才看得清）。
        static func color(_ value: String) -> CGColor? {
            var text = value.trimmingCharacters(in: .whitespaces).lowercased()
            var rgb: (Double, Double, Double)?
            let named: [String: (Double, Double, Double)] = [
                "red": (1, 0, 0), "darkred": (0.55, 0, 0), "maroon": (0.5, 0, 0), "brown": (0.65, 0.16, 0.16),
                "blue": (0, 0, 1), "navy": (0, 0, 0.5), "green": (0, 0.5, 0), "teal": (0, 0.5, 0.5),
                "purple": (0.5, 0, 0.5), "orange": (1, 0.65, 0), "gray": (0.5, 0.5, 0.5), "grey": (0.5, 0.5, 0.5),
                "crimson": (0.86, 0.08, 0.24), "firebrick": (0.7, 0.13, 0.13), "darkblue": (0, 0, 0.55),
                "darkgreen": (0, 0.39, 0), "olive": (0.5, 0.5, 0), "chocolate": (0.82, 0.41, 0.12), "sienna": (0.63, 0.32, 0.18)
            ]
            if let value = named[text] {
                rgb = value
            } else if text.hasPrefix("#") {
                text.removeFirst()
                if text.count == 3 { text = text.map { "\($0)\($0)" }.joined() }
                if text.count >= 6, let number = UInt32(text.prefix(6), radix: 16) {
                    rgb = (Double((number >> 16) & 0xFF) / 255, Double((number >> 8) & 0xFF) / 255, Double(number & 0xFF) / 255)
                }
            } else if text.hasPrefix("rgb") {
                let numbers = text.drop { $0 != "(" }.dropFirst().prefix { $0 != ")" }
                    .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if numbers.count >= 3 {
                    func channel(_ value: String) -> Double {
                        value.hasSuffix("%") ? (Double(value.dropLast()) ?? 0) / 100 : (Double(value) ?? 0) / 255
                    }
                    rgb = (channel(numbers[0]), channel(numbers[1]), channel(numbers[2]))
                }
            }
            guard let (r, g, b) = rgb else { return nil }
            let luminance = 0.299 * r + 0.587 * g + 0.114 * b
            let saturation = max(r, g, b) - min(r, g, b)
            guard saturation > 0.18 || (luminance > 0.25 && luminance < 0.75) else { return nil }
            return CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [CGFloat(r), CGFloat(g), CGFloat(b), 1])
        }

        /// 接近黑色 / 白色 / 灰色的有效颜色（交给主题文字颜色）。
        static func isNeutralColor(_ value: String) -> Bool {
            let text = value.trimmingCharacters(in: .whitespaces).lowercased()
            if ["black", "white", "inherit", "initial", "currentcolor", "windowtext"].contains(text) { return true }
            guard text.hasPrefix("#") || text.hasPrefix("rgb") else { return false }
            return color(text) == nil && (text.count == 4 || text.count == 7 || text.hasPrefix("rgb"))
        }

        private func margin(_ value: String?, scale: Double) -> Double {
            guard typesetting.publisherStyles || value != nil else { return 0 }
            let width = typesetting.pageWidth / (base * scale)
            guard let em = EPUBCSSLength.em(value, fontSize: base, percentBase: width) else { return 0 }
            return min(max(em * base * scale, 0), typesetting.pageHeight * 0.3)
        }

        // MARK: 字体与属性

        func font(_ style: Style) -> CTFont {
            let size = CGFloat(base * style.scale * (style.superscript != 0 ? 0.8 : 1))
            let bold = style.bold || typesetting.boldText
            let light = typesetting.lightText && !bold
            let key = "\(size)|\(bold)|\(light)|\(style.italic)|\(style.fontPath ?? "")"
            if let cached = fontCache[key] { return cached }
            var font: CTFont
            if let fontPath = style.fontPath, let descriptor = publication?.fontDescriptor(at: fontPath) {
                // 书里自带的字体（多为只含标题用字的子集）：缺的字由系统字体补上。
                font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
            } else if let name = typesetting.fontName, !name.isEmpty {
                let candidate = CTFontCreateWithName(name as CFString, size, nil)
                if (CTFontCopyPostScriptName(candidate) as String) == name {
                    font = candidate
                } else {
                    font = CTFontCreateUIFontForLanguage(.system, size, nil) ?? candidate
                }
            } else {
                font = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            }
            if bold, let boldFont = CTFontCreateCopyWithSymbolicTraits(font, size, nil, .traitBold, .traitBold) {
                font = boldFont
            } else if light, style.fontPath == nil, (typesetting.fontName ?? "").isEmpty {
                // 细体：系统字体的 Light 字重（导入的字体文件多为单字重，保持原样）。
                let traits = [kCTFontWeightTrait: NSNumber(value: -0.4)] as CFDictionary
                let attributes = [kCTFontTraitsAttribute: traits] as CFDictionary
                let descriptor = CTFontDescriptorCreateCopyWithAttributes(CTFontCopyFontDescriptor(font), attributes)
                font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
            }
            if style.italic {
                if let italic = CTFontCreateCopyWithSymbolicTraits(font, size, nil, .traitItalic, .traitItalic) {
                    font = italic
                } else {
                    // 中文字体没有斜体：倾斜字形。
                    var matrix = CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0)
                    font = CTFontCreateCopyWithAttributes(font, size, &matrix, nil)
                }
            }
            fontCache[key] = font
            return font
        }

        func textAttributes(_ style: Style) -> [NSAttributedString.Key: Any] {
            var attributes: [NSAttributedString.Key: Any] = [EPUBAttribute.font: font(style)]
            if let color = style.color {
                attributes[EPUBAttribute.foreground] = color
            } else {
                attributes[EPUBAttribute.foregroundFromContext] = true
            }
            if typesetting.letterSpacing != 0 {
                attributes[EPUBAttribute.kern] = NSNumber(value: typesetting.letterSpacing * base * style.scale)
            }
            if style.underline { attributes[EPUBAttribute.underline] = NSNumber(value: CTUnderlineStyle.single.rawValue) }
            if style.strike { attributes[EPUBAttribute.strike] = true }
            if let background = style.background { attributes[EPUBAttribute.background] = background }
            if style.superscript != 0 { attributes[EPUBAttribute.superscript] = NSNumber(value: style.superscript) }
            if typesetting.vertical { attributes[EPUBAttribute.verticalForms] = true }
            return attributes
        }

        // MARK: 段落

        private func ensureParagraph(style: Style) {
            if !inParagraph { beginParagraph(style: blockStyleStack.last ?? style, kind: currentBlockIsHeading ? .heading : .text) }
        }

        private func beginParagraph(style: Style, kind: ParagraphKind) {
            inParagraph = true
            paragraphStart = output.length
            paragraphStyle = style
            paragraphKind = kind
            paragraphHasRuby = false
            strippedIndent = 0
            lastWasSpace = true
        }

        func endParagraph() {
            guard inParagraph else { return }
            inParagraph = false
            // 去掉段尾空格和段尾的 <br/>（浏览器里块末尾的换行不产生空行：<h2>第一章<br/><b></b></h2>）
            while output.length > paragraphStart {
                let last = output.mutableString.character(at: output.length - 1)
                guard last == 0x20 || last == 0x2028 else { break }
                output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
            }
            // 段首的 <br/> 同样不产生空行（<h1><br/>第一部</h1> 除外：标题前留一行是作者有意为之，保留）
            while output.length > paragraphStart, paragraphKind != .heading,
                  output.mutableString.character(at: paragraphStart) == 0x2028 {
                output.deleteCharacters(in: NSRange(location: paragraphStart, length: 1))
            }
            guard output.length > paragraphStart else {
                return
            }
            let attributes = textAttributes(paragraphStyle)
            output.append(NSAttributedString(string: "\n", attributes: attributes))
            let range = NSRange(location: paragraphStart, length: output.length - paragraphStart)
            output.addAttribute(EPUBAttribute.paragraph, value: makeParagraphStyle(), range: range)
            if paragraphKind == .heading { output.addAttribute(EPUBAttribute.heading, value: true, range: range) }
            pendingMargin = 0
            lastWasSpace = true
        }

        private func makeParagraphStyle() -> CTParagraphStyle {
            let style = paragraphStyle
            let fontSize = base * style.scale
            var alignment: CTTextAlignment
            var indent: Double = 0
            switch paragraphKind {
            case .image:
                alignment = .center
            case .heading:
                alignment = style.alignment ?? .left
                indent = (style.indentEm ?? 0) * fontSize
            case .text:
                // 书里没写对齐方式时用阅读设置的对齐方式（左对齐 / 两端对齐 / 居中）。
                let preferred: CTTextAlignment = typesetting.textAlignment == 0 ? .left : (typesetting.textAlignment == 2 ? .center : .justified)
                alignment = typesetting.publisherStyles ? (style.alignment ?? preferred) : (style.alignment == .center || style.alignment == .right ? style.alignment! : preferred)
                if alignment == .center || alignment == .right {
                    indent = 0
                } else if typesetting.publisherStyles, let css = style.indentEm {
                    indent = (css > 0 ? css : Double(strippedIndent)) * fontSize
                } else {
                    indent = typesetting.indentEm * fontSize
                }
            }
            var lineSpacing = paragraphKind == .image ? 0 : typesetting.lineSpacing
            if paragraphHasRuby { lineSpacing += fontSize * 0.45 }
            let before = paragraphKind == .image ? min(pendingMargin, 8) : pendingMargin
            return EPUBContentBuilder.paragraphStyle(
                alignment: alignment, firstIndent: CGFloat(indent + style.leftPt), headIndent: CGFloat(style.leftPt),
                tailIndent: CGFloat(style.rightPt), lineSpacing: CGFloat(lineSpacing),
                spacingBefore: CGFloat(before), spacingAfter: CGFloat(paragraphKind == .image ? 4 : typesetting.paragraphSpacing)
            )
        }

        // MARK: 文字

        private func appendText(_ source: String, style: Style) {
            let raw = typesetting.textTransform?.apply(source) ?? source
            var text: String
            if style.preformatted {
                text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\u{2028}")
            } else {
                var collapsed = ""
                collapsed.reserveCapacity(raw.count)
                var space = false
                for scalar in raw.unicodeScalars {
                    if scalar == " " || scalar == "\n" || scalar == "\t" || scalar == "\r" || scalar == "\u{0C}" {
                        space = true
                        continue
                    }
                    if space { collapsed.append(" "); space = false }
                    collapsed.unicodeScalars.append(scalar)
                }
                if space { collapsed.append(" ") }
                text = collapsed
            }
            guard !text.isEmpty else { return }
            if !inParagraph {
                // 段落之间只有空白：不开新段落。
                if text.trimmingCharacters(in: .whitespaces).isEmpty { return }
                ensureParagraph(style: style)
            }
            if lastWasSpace, text.hasPrefix(" ") { text.removeFirst() }
            if output.length == paragraphStart {
                // 段首的全角空格 / 不换行空格交给缩进处理（文字里不保留，换设置时位置不变）。
                while let first = text.unicodeScalars.first, first == "\u{3000}" || first == "\u{00A0}" || first == " " {
                    text.unicodeScalars.removeFirst()
                    if first != " " { strippedIndent += first == "\u{3000}" ? 1 : 0 }
                }
            }
            guard !text.isEmpty else { return }
            output.append(NSAttributedString(string: text, attributes: textAttributes(style)))
            lastWasSpace = text.hasSuffix(" ")
        }

        private func appendRaw(_ text: String, style: Style) {
            output.append(NSAttributedString(string: text, attributes: textAttributes(style)))
            lastWasSpace = text.hasSuffix(" ")
        }

        private func recordAnchor(_ element: Element) {
            for key in [element.id(), (try? element.attr("name")) ?? ""] where !key.isEmpty && anchors[key] == nil {
                anchors[key] = output.length
            }
        }

        // MARK: 注音（ruby）

        private func handleRuby(_ element: Element, style: Style) {
            ensureParagraph(style: style)
            var baseText = ""
            func emit(annotation: String?) {
                let text = baseText.trimmingCharacters(in: .whitespacesAndNewlines)
                baseText = ""
                guard !text.isEmpty else { return }
                var attributes = textAttributes(style)
                if let annotation, !annotation.isEmpty {
                    let rubyAttributes = [kCTRubyAnnotationSizeFactorAttributeName: NSNumber(value: 0.5)] as CFDictionary
                    let ruby = CTRubyAnnotationCreateWithAttributes(.auto, .auto, .before, annotation as CFString, rubyAttributes)
                    attributes[EPUBAttribute.ruby] = ruby
                    paragraphHasRuby = true
                }
                output.append(NSAttributedString(string: text, attributes: attributes))
                lastWasSpace = false
            }
            for node in element.getChildNodes() {
                if let text = node as? TextNode {
                    baseText += text.getWholeText()
                } else if let child = node as? Element {
                    switch child.tagName().lowercased() {
                    case "rt": emit(annotation: ((try? child.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                    case "rp": continue
                    default: baseText += (try? child.text()) ?? ""
                    }
                }
            }
            emit(annotation: nil)
        }

        // MARK: 图片

        private func handleImage(_ element: Element, tag: String, style: Style, declarations: [String: String], displayBlock: Bool) {
            var src = ""
            for key in ["src", "xlink:href", "href", "data-src"] where src.isEmpty {
                src = ((try? element.attr(key)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !src.isEmpty, let ref = EPUBPublication.resolve(src, relativeTo: path) else { return }
            let alt = (try? element.attr("alt")) ?? ""
            recordAnchor(element)
            var natural = CGSize(width: 300, height: 400)
            if let size = publication?.imageSize(at: ref.path), size.width > 0, size.height > 0 { natural = size }
            guard publication == nil || publication!.contains(ref.path) else { return }
            let width = CGFloat(typesetting.pageWidth)
            let height = CGFloat(typesetting.pageHeight)
            let container = CGFloat(style.containerWidth > 0 ? min(style.containerWidth, typesetting.pageWidth) : typesetting.pageWidth)
            let fontSize = CGFloat(base * style.scale)

            if fullPageImage {
                endParagraph()
                if output.length > 0 { breaks.insert(output.length) }
                appendImage(EPUBImageRun(path: ref.path, size: CGSize(width: width, height: height), fullPage: true, alt: alt),
                            ascent: 1, descent: 0, width: 1, style: style, ownParagraph: true)
                breaks.insert(output.length)
                return
            }

            let ratio = natural.height / max(natural.width, 1)
            // CSS 指定的宽 / 高
            var cssWidth: CGFloat?
            if let value = declarations["width"]?.lowercased() {
                if value.hasSuffix("%"), let number = Double(value.dropLast()) { cssWidth = container * CGFloat(number / 100) }
                else if let em = EPUBCSSLength.em(value, fontSize: base) { cssWidth = CGFloat(em) * CGFloat(base) * (value.hasSuffix("em") ? CGFloat(style.scale) : 1) }
            }
            var cssHeight: CGFloat?
            if let value = declarations["height"]?.lowercased(), !value.hasSuffix("%"), let em = EPUBCSSLength.em(value, fontSize: base) {
                cssHeight = CGFloat(em) * CGFloat(base) * (value.hasSuffix("em") ? CGFloat(style.scale) : 1)
            }
            // 小图（生僻字图、图标）随文字排在行内。
            let smallNatural = natural.height <= fontSize * 2.2 && natural.width <= fontSize * 4
            let smallCSS = (cssHeight.map { $0 <= fontSize * 2 } ?? false)
            let hasTextAround = inParagraph && output.length > paragraphStart
            if (smallNatural || smallCSS) && (hasTextAround || !displayBlock) {
                let h = min(cssHeight ?? fontSize, fontSize * 1.2)
                let w = h / max(ratio, 0.01)
                ensureParagraph(style: style)
                let font = self.font(style)
                let descent = CTFontGetDescent(font)
                appendImage(EPUBImageRun(path: ref.path, size: CGSize(width: w, height: h), fullPage: false, alt: alt),
                            ascent: h - descent, descent: descent, width: w, style: style, ownParagraph: false)
                return
            }
            // 块级图片：宽不超过版心、高不超过一页，等比缩放，不会被压扁。
            if typesetting.vertical {
                endParagraph()
                if output.length > 0 { breaks.insert(output.length) }
                appendImage(EPUBImageRun(path: ref.path, size: CGSize(width: width, height: height), fullPage: true, alt: alt),
                            ascent: 1, descent: 0, width: 1, style: style, ownParagraph: true)
                breaks.insert(output.length)
                return
            }
            // 没写宽度：不放大，宽不超过包含块。
            var w = cssWidth ?? min(natural.width, container)
            if cssWidth == nil, let cssHeight { w = cssHeight / max(ratio, 0.01) }
            w = min(max(w, 8), width)
            var h = w * ratio
            let maxHeight = max(height - CGFloat(typesetting.paragraphSpacing) - 12, 40)
            if h > maxHeight {
                h = maxHeight
                w = h / max(ratio, 0.01)
            }
            endParagraph()
            appendImage(EPUBImageRun(path: ref.path, size: CGSize(width: w, height: h), fullPage: false, alt: alt),
                        ascent: h, descent: 0, width: w, style: style, ownParagraph: true)
        }

        private func appendImage(_ run: EPUBImageRun, ascent: CGFloat, descent: CGFloat, width: CGFloat, style: Style, ownParagraph: Bool) {
            if ownParagraph {
                var imageStyle = style
                imageStyle.alignment = .center
                imageStyle.indentEm = 0
                beginParagraph(style: imageStyle, kind: .image)
            }
            var attributes = textAttributes(style)
            attributes[EPUBAttribute.image] = run
            if let delegate = EPUBContentBuilder.runDelegate(ascent: ascent, descent: descent, width: width) {
                attributes[EPUBAttribute.runDelegate] = delegate
            }
            output.append(NSAttributedString(string: "\u{FFFC}", attributes: attributes))
            lastWasSpace = false
            if ownParagraph { endParagraph() }
        }

        // MARK: 链接

        private func linkTarget(href: String, type: String, element: Element) -> EPUBLinkTarget {
            if let ref = EPUBPublication.resolve(href, relativeTo: path) {
                let className = ((try? element.className()) ?? "").lowercased()
                let note = type.contains("noteref") || ((try? element.attr("role")) ?? "") == "doc-noteref"
                    || className.contains("duokan-footnote") || className.contains("footnote-ref") || className.contains("noteref")
                return EPUBLinkTarget(path: ref.path, fragment: ref.fragment, external: nil, isNoteRef: note)
            }
            return EPUBLinkTarget(path: nil, fragment: nil, external: href, isNoteRef: false)
        }
    }

    // MARK: - CoreText 工具

    final class RunMetrics {
        let ascent: CGFloat
        let descent: CGFloat
        let width: CGFloat
        init(ascent: CGFloat, descent: CGFloat, width: CGFloat) {
            self.ascent = ascent
            self.descent = descent
            self.width = width
        }
    }

    static func runDelegate(ascent: CGFloat, descent: CGFloat, width: CGFloat) -> CTRunDelegate? {
        var callbacks = CTRunDelegateCallbacks(
            version: kCTRunDelegateVersion1,
            dealloc: { pointer in Unmanaged<RunMetrics>.fromOpaque(pointer).release() },
            getAscent: { pointer in Unmanaged<RunMetrics>.fromOpaque(pointer).takeUnretainedValue().ascent },
            getDescent: { pointer in Unmanaged<RunMetrics>.fromOpaque(pointer).takeUnretainedValue().descent },
            getWidth: { pointer in Unmanaged<RunMetrics>.fromOpaque(pointer).takeUnretainedValue().width }
        )
        let pointer = Unmanaged.passRetained(RunMetrics(ascent: ascent, descent: descent, width: width)).toOpaque()
        guard let delegate = CTRunDelegateCreate(&callbacks, pointer) else {
            Unmanaged<RunMetrics>.fromOpaque(pointer).release()
            return nil
        }
        return delegate
    }

    static func paragraphStyle(alignment: CTTextAlignment, firstIndent: CGFloat, headIndent: CGFloat, tailIndent: CGFloat,
                               lineSpacing: CGFloat, spacingBefore: CGFloat, spacingAfter: CGFloat) -> CTParagraphStyle {
        let align = UnsafeMutablePointer<CTTextAlignment>.allocate(capacity: 1)
        align.initialize(to: alignment)
        defer { align.deallocate() }
        let breakMode = UnsafeMutablePointer<CTLineBreakMode>.allocate(capacity: 1)
        breakMode.initialize(to: .byWordWrapping)
        defer { breakMode.deallocate() }
        let floats = UnsafeMutablePointer<CGFloat>.allocate(capacity: 7)
        defer { floats.deallocate() }
        floats[0] = max(firstIndent, 0)
        floats[1] = max(headIndent, 0)
        floats[2] = -max(tailIndent, 0)
        floats[3] = max(lineSpacing, 0)
        floats[4] = max(lineSpacing, 0)
        floats[5] = max(spacingBefore, 0)
        floats[6] = max(spacingAfter, 0)
        let size = MemoryLayout<CGFloat>.size
        let settings: [CTParagraphStyleSetting] = [
            CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: UnsafeRawPointer(align)),
            CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: UnsafeRawPointer(breakMode)),
            CTParagraphStyleSetting(spec: .firstLineHeadIndent, valueSize: size, value: UnsafeRawPointer(floats)),
            CTParagraphStyleSetting(spec: .headIndent, valueSize: size, value: UnsafeRawPointer(floats + 1)),
            CTParagraphStyleSetting(spec: .tailIndent, valueSize: size, value: UnsafeRawPointer(floats + 2)),
            CTParagraphStyleSetting(spec: .minimumLineSpacing, valueSize: size, value: UnsafeRawPointer(floats + 3)),
            CTParagraphStyleSetting(spec: .maximumLineSpacing, valueSize: size, value: UnsafeRawPointer(floats + 4)),
            CTParagraphStyleSetting(spec: .paragraphSpacingBefore, valueSize: size, value: UnsafeRawPointer(floats + 5)),
            CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: size, value: UnsafeRawPointer(floats + 6))
        ]
        return settings.withUnsafeBufferPointer { buffer in
            CTParagraphStyleCreate(buffer.baseAddress, buffer.count)
        }
    }
}

/// 中文排版规则（参考 W3C clreq《中文排版需求》、JIS X 4051 与 KOReader/crengine 的做法）：
/// - 禁则：行首不出现「，。、；：？！」』）】》…」这类结束标点，行尾不出现「「『（【《」这类开始标点；
///   「……」「——」不从中间断开。
/// - 标点挤压：相邻两个全角标点（如「：「」「。」」「」，」）之间的空白压掉半个字，不出现一个字宽的空洞。
public enum EPUBCJKRules {
    /// 不能出现在行首的字符。
    public static let noLineStart: Set<unichar> = Set("，。、；：？！」』）】》〉〕｝〗〙’”．,.;:?!)]}%‰℃°・·ー～ぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮヵヶ々〻".utf16)
    /// 不能出现在行尾的字符。
    public static let noLineEnd: Set<unichar> = Set("「『（【《〈〔｛〖〘‘“([{$¥￥#".utf16)
    /// 两个相同字符成对出现时不从中间断开（省略号、破折号）。
    public static let inseparable: Set<unichar> = Set("…—".utf16)

    /// 结束类全角标点（字形靠左、右侧留白）。
    static let closingPunctuation: Set<unichar> = Set("，。、；：」』）】》〉〕｝〗〙".utf16)
    /// 开始类全角标点（字形靠右、左侧留白）。
    static let openingPunctuation: Set<unichar> = Set("「『（【《〈〔｛〖〘".utf16)

    /// 在 offset 处换行（offset 是下一行第一个字）是否违反禁则。
    public static func breakViolates(_ text: NSString, at offset: Int) -> Bool {
        guard offset > 0, offset < text.length else { return false }
        let next = text.character(at: offset)
        let previous = text.character(at: offset - 1)
        if next == 0x0A || next == 0x2028 { return false }
        if noLineStart.contains(next) || noLineEnd.contains(previous) { return true }
        if previous == next, inseparable.contains(next) { return true }
        return false
    }

    /// 标点挤压：给相邻全角标点中的前一个加负字距（不改文字，只改字宽）。
    static func compressPunctuation(in string: NSMutableAttributedString, letterSpacing: Double) {
        let text = string.mutableString
        let length = text.length
        guard length > 1 else { return }
        let fontKey = EPUBAttribute.font
        let kernKey = EPUBAttribute.kern
        var index = 0
        while index < length - 1 {
            let current = text.character(at: index)
            let next = text.character(at: index + 1)
            let currentIsPunctuation = closingPunctuation.contains(current) || openingPunctuation.contains(current)
            let nextIsPunctuation = closingPunctuation.contains(next) || openingPunctuation.contains(next)
            // 开始标点后接结束标点（「」空引号）不压。
            if currentIsPunctuation, nextIsPunctuation, !(openingPunctuation.contains(current) && closingPunctuation.contains(next)),
               let font = string.attribute(fontKey, at: index, effectiveRange: nil) {
                let ctFont = font as! CTFont
                let size = Double(CTFontGetSize(ctFont))
                let kern = letterSpacing * size - size * 0.5
                string.addAttribute(kernKey, value: NSNumber(value: kern), range: NSRange(location: index, length: 1))
            }
            index += 1
        }
    }
}

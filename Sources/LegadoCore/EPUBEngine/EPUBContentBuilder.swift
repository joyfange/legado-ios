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
    /// 繁简转换（逐个文字节点）+ 替换净化（整章纯文字上匹配、保留格式）+ 手动编辑正文（换了才会改变文字，所以作为排版设置的一部分参与缓存比较）。
    public var textTransform: EPUBTextTransformer?
    /// 阅读设置「章节标题样式」覆盖书里的标题（h1～h3）样式；nil 按原书。
    public var headingStyle: EPUBHeadingStyle?
    /// 排版前对整章文字属性的调整（正则高亮规则里的字体 / 字号 / 字重：在分页前生效，分页按改过的字号算）。
    public var attributeTransform: EPUBAttributeTransformer?

    public init(fontSize: Double = 18, fontName: String? = nil, boldText: Bool = false, lineSpacing: Double = 10,
                paragraphSpacing: Double = 4, letterSpacing: Double = 0, indentEm: Double = 2,
                publisherStyles: Bool = true, vertical: Bool = false, pageWidth: Double = 360, pageHeight: Double = 640,
                textAlignment: Int = 1, lightText: Bool = false, textTransform: EPUBTextTransformer? = nil,
                headingStyle: EPUBHeadingStyle? = nil, attributeTransform: EPUBAttributeTransformer? = nil) {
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
        self.headingStyle = headingStyle
        self.attributeTransform = attributeTransform
    }
}

/// 「章节标题样式」作用在 EPUB 标题（h1～h3）上的简单样式：位置、字号增量、加粗、颜色、上下间距。
public struct EPUBHeadingStyle: Sendable, Hashable {
    /// 0 左对齐、1 居中。
    public var alignment: Int
    /// 标题字号 = 正文字号 + 增量（和文字阅读页一致）。
    public var sizeDelta: Double
    public var bold: Bool
    /// RGBA（0～1）；nil 跟随正文颜色。
    public var color: [Double]?
    public var topSpacing: Double
    public var bottomSpacing: Double

    public init(alignment: Int = 1, sizeDelta: Double = 4, bold: Bool = true, color: [Double]? = nil,
                topSpacing: Double = 0, bottomSpacing: Double = 0) {
        self.alignment = alignment
        self.sizeDelta = sizeDelta
        self.bold = bold
        self.color = color
        self.topSpacing = topSpacing
        self.bottomSpacing = bottomSpacing
    }

    var cgColor: CGColor? {
        guard let color, color.count >= 3 else { return nil }
        return CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(),
                       components: [CGFloat(color[0]), CGFloat(color[1]), CGFloat(color[2]), CGFloat(color.count > 3 ? color[3] : 1)])
    }
}

/// 排版前对整章属性的调整（不改文字，只改字体等属性；`key` 参与排版缓存比较）。
public final class EPUBAttributeTransformer: @unchecked Sendable, Hashable {
    public let key: String
    private let transform: @Sendable (NSMutableAttributedString) -> Void

    public init(key: String, transform: @escaping @Sendable (NSMutableAttributedString) -> Void) {
        self.key = key
        self.transform = transform
    }

    public func apply(_ string: NSMutableAttributedString) {
        guard string.length > 0 else { return }
        transform(string)
    }

    public static func == (lhs: EPUBAttributeTransformer, rhs: EPUBAttributeTransformer) -> Bool { lhs.key == rhs.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

/// 作用在 EPUB 文字上的文本处理：
/// - `transform`：逐个文字节点调用（繁简转换这类逐字处理）；
/// - `replacer`：替换净化规则，整章转成文字后在纯文字上匹配（规则可以跨越 <b>、<span> 等格式标签），
///   替换时保留原来的格式，`@js:` 规则用脚本引擎逐处计算；
/// - `edits`：「编辑正文」保存的改动（按 spine 文件路径），在替换净化之后套用。
/// `key` 描述以上全部内容，用来判断排版缓存是否还能用。
public final class EPUBTextTransformer: @unchecked Sendable, Hashable {
    public let key: String
    private let transform: (@Sendable (String) -> String)?
    public let replacer: EPUBContentReplacer?
    public let edits: [String: [[EPUBTextEdit]]]

    public init(key: String, transform: @escaping @Sendable (String) -> String) {
        self.key = key
        self.transform = transform
        replacer = nil
        edits = [:]
    }

    public init(key: String, node: (@Sendable (String) -> String)?, replacer: EPUBContentReplacer?,
                edits: [String: [[EPUBTextEdit]]] = [:]) {
        self.key = key
        transform = node
        self.replacer = replacer
        self.edits = edits
    }

    /// 整段文字（标题、注释、页眉）：逐字处理 + 替换净化（不含 `@js:` 规则）。
    public func apply(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var value = transform?(text) ?? text
        if let replacer { value = replacer.applyPlain(value) }
        return value
    }

    /// 单个文字节点：只做逐字处理。
    public func applyNode(_ text: String) -> String {
        guard !text.isEmpty, let transform else { return text }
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
    /// 正文里直接写的 <svg>（不是图片文件）：SVG 源码，绘制时由 EPUBSVGRenderer 画成位图。
    public let svgSource: String?

    init(path: String, size: CGSize, fullPage: Bool, fill: Bool = false, alt: String, svgSource: String? = nil) {
        self.path = path
        self.size = size
        self.fullPage = fullPage
        self.fill = fill
        self.alt = alt
        self.svgSource = svgSource
    }
}

/// 表格的一行（占位字符 U+FFFC 上的属性）：每个单元格是一段排好样式的文字，按列宽画成网格。
/// 一行一个占位字符，长表格可以按行分页。
public final class EPUBTableRow: NSObject, @unchecked Sendable {
    public struct Cell: @unchecked Sendable {
        public let text: NSAttributedString
        /// 单元格在行内的横向位置和宽度（pt）。
        public let x: CGFloat
        public let width: CGFloat
        public let background: CGColor?
        public let header: Bool
        /// 单元格的高度（pt）：跨行（rowspan）的单元格从本行顶部一直画到它跨的最后一行底部，其余等于行高。
        public var height: CGFloat = 0
        /// 跨几行（rowspan）。
        public var rowSpan: Int = 1
    }

    public let cells: [Cell]
    public let width: CGFloat
    public let height: CGFloat
    /// 单元格四周留白（pt）。
    public let padding: CGFloat
    /// 画网格线（书里的表格有边框时）。
    public let bordered: Bool
    public let borderColor: CGColor?
    public let isFirst: Bool
    public let isLast: Bool
    /// 跨行单元格把几行连成一组：组里第一行记下整组的高度，分页时整组放不下就一起挪到下一页（不把合并的单元格切开）。
    public let groupHeight: CGFloat
    /// 本行底边上被跨行单元格盖住、不画横线的区间（x, 宽度）。
    public let bottomGaps: [CGRect]

    init(cells: [Cell], width: CGFloat, height: CGFloat, padding: CGFloat, bordered: Bool, borderColor: CGColor?,
         isFirst: Bool, isLast: Bool, groupHeight: CGFloat = 0, bottomGaps: [CGRect] = []) {
        self.cells = cells.map { cell in
            var value = cell
            if value.height <= 0 { value.height = height }
            return value
        }
        self.width = width
        self.height = height
        self.padding = padding
        self.bordered = bordered
        self.borderColor = borderColor
        self.isFirst = isFirst
        self.isLast = isLast
        self.groupHeight = groupHeight
        self.bottomGaps = bottomGaps
    }

    /// 本行（含往下跨行的单元格）画出来的总高度。
    public var drawnHeight: CGFloat { cells.reduce(height) { max($0, $1.height) } }

    /// 单元格文字在单元格里的排版框（CoreText 坐标，rowTop 是本行顶边的 y，y 向上）。
    public func textRect(of cell: Cell, originX: CGFloat, rowTop: CGFloat) -> CGRect {
        CGRect(x: originX + cell.x + padding, y: rowTop - cell.height + padding,
               width: max(cell.width - padding * 2, 4), height: max(cell.height - padding * 2, 4))
    }

    /// 全部单元格的文字（朗读、复制用）。
    public var plainText: String {
        cells.map { $0.text.string.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "　")
    }
}

/// 书里 CSS 的一条边框线（border-top / border-bottom / border-left / border-right）。
public struct EPUBBorderSide: @unchecked Sendable {
    /// 线宽（pt）。
    public let width: CGFloat
    /// 0 实线、1 双线、2 点线、3 虚线。
    public let style: Int
    /// nil 用主题文字颜色（书里写的黑 / 白 / 灰这类中性色交给主题，夜间也看得清）。
    public let color: CGColor?
}

/// 块级元素（div、p、h3…）的「盒子」：书里 CSS 给它的边框、底色和内边距。
/// 作为属性挂在这个块里的每个字上（外层在前），绘制时按本页上这个块占的行画出背景和边框
/// ——h3 下面的点线、内容简介上下的粗细双线、制作说明的半透明底框都是这样画出来的。
/// 只改画法、不改文字，同一章在任何设置下生成的文字不变，阅读位置不受影响。
public final class EPUBBlockBox: NSObject, @unchecked Sendable {
    /// 嵌套深度（外层小）：先画外层，再画里层。
    public let depth: Int
    /// 盒子左右边缘离正文区左右边缘的距离（pt，含外层的边距）。
    public let left: CGFloat
    public let right: CGFloat
    /// 文字到盒子上下边框之间的空白（padding-top / padding-bottom，pt）。
    public internal(set) var paddingTop: CGFloat
    public internal(set) var paddingBottom: CGFloat
    public let top: EPUBBorderSide?
    public let bottom: EPUBBorderSide?
    public let leftSide: EPUBBorderSide?
    public let rightSide: EPUBBorderSide?
    public let background: CGColor?
    public let cornerRadius: CGFloat
    /// 这个块在本章文字里的范围（替换净化之后重新算过）。
    public internal(set) var range = NSRange(location: NSNotFound, length: 0)

    init(depth: Int, left: CGFloat, right: CGFloat, paddingTop: CGFloat, paddingBottom: CGFloat,
         top: EPUBBorderSide?, bottom: EPUBBorderSide?, leftSide: EPUBBorderSide?, rightSide: EPUBBorderSide?,
         background: CGColor?, cornerRadius: CGFloat) {
        self.depth = depth
        self.left = left
        self.right = right
        self.paddingTop = paddingTop
        self.paddingBottom = paddingBottom
        self.top = top
        self.bottom = bottom
        self.leftSide = leftSide
        self.rightSide = rightSide
        self.background = background
        self.cornerRadius = cornerRadius
    }

    public var drawsSomething: Bool { top != nil || bottom != nil || leftSide != nil || rightSide != nil || background != nil }
}

/// <hr> 水平线：文字仍是「―――」（位置、朗读、搜索不变），横排绘制时不画这几个字，改画一条贯穿整行宽度的线。
public final class EPUBRule: NSObject, @unchecked Sendable {
    public let side: EPUBBorderSide
    /// 线左右两端离正文区边缘的距离（pt）。
    public let left: CGFloat
    public let right: CGFloat

    init(side: EPUBBorderSide, left: CGFloat, right: CGFloat) {
        self.side = side
        self.left = left
        self.right = right
    }
}

/// 有文字的页面上的背景图（body { background: url(...) no-repeat bottom right; background-size: auto 55% }）：
/// 这一章的每一页都在文字下面画这张图（制作说明页右下角的插画）。
public struct EPUBPageBackground: Sendable, Equatable {
    public let path: String
    /// 图在页面里的对齐位置（0 左 / 上，1 右 / 下）。
    public let alignX: CGFloat
    public let alignY: CGFloat
    /// background-size：cover / contain 铺满；否则按宽、高（页面的比例，nil 表示 auto 按图片比例）。
    public let cover: Bool
    public let contain: Bool
    public let widthFraction: CGFloat?
    public let heightFraction: CGFloat?
    public let repeats: Bool

    /// 图在 bounds 里画的位置（图片原始大小 imageSize）。
    public func rect(in bounds: CGRect, imageSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        var size: CGSize
        if cover || contain {
            let factor = cover ? max(bounds.width / imageSize.width, bounds.height / imageSize.height)
                               : min(bounds.width / imageSize.width, bounds.height / imageSize.height)
            size = CGSize(width: imageSize.width * factor, height: imageSize.height * factor)
        } else {
            switch (widthFraction, heightFraction) {
            case let (w?, h?): size = CGSize(width: bounds.width * w, height: bounds.height * h)
            case let (w?, nil): size = CGSize(width: bounds.width * w, height: bounds.width * w * imageSize.height / imageSize.width)
            case let (nil, h?): size = CGSize(width: bounds.height * h * imageSize.width / imageSize.height, height: bounds.height * h)
            default:
                // auto：按图片原始大小（pt），太大就等比缩到放得下。
                let factor = min(1, bounds.width / imageSize.width, bounds.height / imageSize.height)
                size = CGSize(width: imageSize.width * factor, height: imageSize.height * factor)
            }
        }
        return CGRect(x: bounds.minX + (bounds.width - size.width) * alignX, y: bounds.minY + (bounds.height - size.height) * alignY,
                      width: size.width, height: size.height)
    }
}

/// 行内底色块的内边距（pt）和圆角。
public final class EPUBInlineBox: NSObject, @unchecked Sendable {
    public let paddingX: CGFloat
    public let paddingY: CGFloat
    public let cornerRadius: CGFloat

    init(paddingX: CGFloat, paddingY: CGFloat, cornerRadius: CGFloat) {
        self.paddingX = paddingX
        self.paddingY = paddingY
        self.cornerRadius = cornerRadius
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
    /// 这个字所在的块级盒子（[EPUBBlockBox]，外层在前）：画块的背景和边框。
    public static var blocks: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBBlocks") }
    /// <hr> 水平线（EPUBRule）：横排时不画字，画一条线。
    public static var rule: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBRule") }
    /// 行内文字底色的内边距和圆角（EPUBInlineBox）：章节序号「第一章」那样的色块。
    public static var inlineBox: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBInlineBox") }
    /// 表格的一行（EPUBTableRow）。
    public static var tableRow: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBTableRow") }
    /// 字体没有粗体字形时的「伪粗体」：再错开这么多 pt 画一遍（NSNumber）。
    public static var syntheticBold: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBSyntheticBold") }
    /// 书里 CSS 的 text-decoration-style：1 双线、2 点线、3 虚线、4 波浪线（NSNumber）。
    public static var decorationStyle: NSAttributedString.Key { NSAttributedString.Key("LegadoEPUBDecorationStyle") }
    static var font: NSAttributedString.Key { NSAttributedString.Key(kCTFontAttributeName as String) }
    static var foregroundFromContext: NSAttributedString.Key { NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String) }
    static var foreground: NSAttributedString.Key { NSAttributedString.Key(kCTForegroundColorAttributeName as String) }
    static var paragraph: NSAttributedString.Key { NSAttributedString.Key(kCTParagraphStyleAttributeName as String) }
    static var kern: NSAttributedString.Key { NSAttributedString.Key(kCTKernAttributeName as String) }
    static var underline: NSAttributedString.Key { NSAttributedString.Key(kCTUnderlineStyleAttributeName as String) }
    static var superscript: NSAttributedString.Key { NSAttributedString.Key(kCTSuperscriptAttributeName as String) }
    static var runDelegate: NSAttributedString.Key { NSAttributedString.Key(kCTRunDelegateAttributeName as String) }
    static var verticalForms: NSAttributedString.Key { NSAttributedString.Key(kCTVerticalFormsAttributeName as String) }
    /// 描边宽度（字号的百分比，负数表示填充 + 描边）：竖排的伪粗体（CTFrameDraw 整页绘制，不能错开重画）。
    static var strokeWidth: NSAttributedString.Key { NSAttributedString.Key(kCTStrokeWidthAttributeName as String) }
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
    /// 替换净化、编辑正文造成的偏移变化：书的原文偏移（base）↔ 显示文字的偏移。
    /// 阅读位置同时记 base，换了规则后仍回到同一个字。
    public let offsetMap: EPUBOffsetMap
    /// 「编辑正文」的基准文字：书的原文套用已保存的编辑之后、替换净化之前的文字（nil 表示和显示的文字相同）。
    /// 新的编辑按这份文字记位置，之后净化规则怎么改都找得到。
    public let editBaseText: String?
    /// 基准文字 ↔ 显示文字（替换净化等）的偏移变化。
    public let editBaseMap: EPUBOffsetMap
    /// 编辑正文里找不到原位置、这次没有套用的改动数（原文或旧版本的规则变了）。
    public let unappliedEdits: Int
    /// 有文字的页面上的背景图（每一页都画）；nil 没有。
    public let pageBackground: EPUBPageBackground?

    init(spineIndex: Int, path: String, attributedString: NSAttributedString, anchors: [String: Int], breaks: [Int], title: String,
         offsetMap: EPUBOffsetMap = EPUBOffsetMap(), editBaseText: String? = nil, editBaseMap: EPUBOffsetMap = EPUBOffsetMap(),
         unappliedEdits: Int = 0, pageBackground: EPUBPageBackground? = nil) {
        self.pageBackground = pageBackground
        self.spineIndex = spineIndex
        self.path = path
        self.attributedString = attributedString
        self.anchors = anchors
        self.breaks = breaks
        self.title = title
        self.offsetMap = offsetMap
        self.editBaseText = editBaseText
        self.editBaseMap = editBaseMap
        self.unappliedEdits = unappliedEdits
    }

    /// 编辑正文保存：把对显示文字的修改换算成对基准文字（替换净化之前）的修改。
    public func anchoredEdits(to edited: String) -> [EPUBTextEdit] {
        EPUBTextDiff.anchoredEdits(displayed: text, edited: edited, base: editBaseText ?? text, map: editBaseMap)
    }

    public var text: String { attributedString.string }
    public var length: Int { attributedString.length }
}

/// 章节里搜索到的一处：正文文字里的位置，或者表格某一行（单元格文字在占位字符里，按这一行的位置跳转）。
public struct EPUBTextMatch: Sendable, Equatable {
    /// 本 spine 文字里的偏移（表格里的命中是这一行占位字符的位置）。
    public let offset: Int
    public let snippet: String
    /// 关键字在 snippet 里的范围（UTF-16）。
    public let match: NSRange
    public let inTable: Bool
}

extension EPUBChapterContent {
    /// 本章的表格行（占位字符的位置 → 行）。
    public var tableRows: [(offset: Int, row: EPUBTableRow)] {
        var rows: [(offset: Int, row: EPUBTableRow)] = []
        attributedString.enumerateAttribute(EPUBAttribute.tableRow, in: NSRange(location: 0, length: attributedString.length), options: []) { value, range, _ in
            if let row = value as? EPUBTableRow { rows.append((range.location, row)) }
        }
        return rows
    }

    /// 在本章里找关键字：正文文字 + 表格单元格里的文字（单元格文字不在正文里，单独查），按位置排好。
    public func matches(of query: String, limit: Int = 300, before: Int = 18, after: Int = 40) -> [EPUBTextMatch] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, limit > 0 else { return [] }
        func clean(_ value: String) -> String {
            value.replacingOccurrences(of: "\u{FFFC}", with: " ").replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\u{2028}", with: " ")
        }
        func scan(_ text: NSString, limit: Int, found: (NSRange, NSString) -> Void) {
            var range = NSRange(location: 0, length: text.length)
            var count = 0
            while count < limit, range.length > 0 {
                let hit = text.range(of: needle, options: [.caseInsensitive], range: range)
                guard hit.location != NSNotFound, hit.length > 0 else { break }
                found(hit, text)
                count += 1
                let next = NSMaxRange(hit)
                range = NSRange(location: next, length: text.length - next)
            }
        }
        var result: [EPUBTextMatch] = []
        scan(text as NSString, limit: limit) { hit, text in
            let start = max(hit.location - before, 0)
            let end = min(NSMaxRange(hit) + after, text.length)
            result.append(EPUBTextMatch(offset: hit.location, snippet: clean(text.substring(with: NSRange(location: start, length: end - start))),
                                        match: NSRange(location: hit.location - start, length: hit.length), inTable: false))
        }
        for (offset, row) in tableRows {
            let rowText = row.plainText as NSString
            scan(rowText, limit: limit) { hit, text in
                let start = max(hit.location - before, 0)
                let end = min(NSMaxRange(hit) + after, text.length)
                result.append(EPUBTextMatch(offset: offset, snippet: clean(text.substring(with: NSRange(location: start, length: end - start))),
                                            match: NSRange(location: hit.location - start, length: hit.length), inTable: true))
            }
        }
        result.sort { $0.offset < $1.offset }
        return Array(result.prefix(limit))
    }

    /// 朗读的段落：从 `offset` 读到本 spine 结尾，每段一行文字和它的范围（第一段从 `offset` 所在处开始）。
    /// 表格的一行读出各单元格的文字；只有图片、空白的段落跳过。
    public func speechParagraphs(from offset: Int) -> [(text: String, range: NSRange)] {
        let text = self.text as NSString
        var result: [(text: String, range: NSRange)] = []
        var start = 0
        let begin = min(max(offset, 0), text.length)
        while start < text.length {
            var end = start
            while end < text.length, text.character(at: end) != 0x0A { end += 1 }
            if end > begin {
                let from = max(start, begin)
                let range = NSRange(location: from, length: end - from)
                var raw = text.substring(with: range)
                if range.length == 1, let row = attributedString.attribute(EPUBAttribute.tableRow, at: from, effectiveRange: nil) as? EPUBTableRow {
                    raw = row.plainText
                }
                raw = raw
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                    .replacingOccurrences(of: "\u{2028}", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append((text: raw, range: range)) }
            }
            start = end + 1
        }
        return result
    }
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
        let builder = Builder(path: path, spineIndex: spineIndex, publication: publication, typesetting: typesetting)
        builder.run(html: html)
        return EPUBChapterContent(spineIndex: spineIndex, path: path, attributedString: builder.result(),
                                  anchors: builder.anchors, breaks: builder.breaks.sorted(), title: builder.title,
                                  offsetMap: builder.offsetMap, editBaseText: builder.editBaseText,
                                  editBaseMap: builder.editBaseMap, unappliedEdits: builder.unappliedEdits,
                                  pageBackground: builder.pageBackground)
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
        /// CSS text-emphasis 的着重号（•、﹅…）；nil 没有。
        var emphasis: String?
        /// 着重号在字下面（text-emphasis-position: under，中文书常用）。
        var emphasisUnder = false
        /// text-decoration-style：0 实线、1 双线、2 点线、3 虚线、4 波浪线。
        var decorationStyle = 0
        /// 行内底色块的内边距和圆角（有 background-color 的 span）。
        var inlineBox: EPUBInlineBox?
    }

    enum Display { case block, inline, none, listItem }

    final class Builder {
        let path: String
        let spineIndex: Int
        let publication: EPUBPublication?
        let typesetting: EPUBTypesetting
        let output = NSMutableAttributedString()
        var anchors: [String: Int] = [:]
        var breaks: Set<Int> = []
        var title = ""
        /// 替换净化、编辑正文造成的偏移变化。
        var offsetMap = EPUBOffsetMap()
        /// 编辑正文的基准文字（替换净化之前）和它到显示文字的偏移变化、没套用上的编辑数。
        var editBaseText: String?
        var editBaseMap = EPUBOffsetMap()
        var unappliedEdits = 0
        /// 正文里直接写的 <svg> 的序号（生成唯一的图片键）。
        private var inlineSVGCount = 0
        /// 着重号用的注音对象（每种着重号两个，相邻的字轮流用，免得合成一个注音）。
        private var emphasisAnnotations: [String: [CTRubyAnnotation]] = [:]
        var sheet = EPUBStyleSheet()
        /// 第一个外部样式表的路径（背景图 url 相对它解析）。
        var sheetBasePath: String?
        /// 有文字的页面上的背景图（body 的 background-image）。
        var pageBackground: EPUBPageBackground?
        /// 正在里面的、有边框或底色的块的层数。
        private var boxDepth = 0
        /// 不参与外边距合并的空白（盒子的边框 + 内边距，以及被它们隔开的外边距）。CSS 里外边距不会穿过边框 / 内边距合并。
        private var lockedSpacing: Double = 0
        /// 还开着的有边框 / 底色的块：打开时已锁定的空白，和第一段文字前盒子里面的那段外边距（算出来后画边框时用）。
        private var openBoxes: [(lockedAtOpen: Double, innerTop: Double?)] = []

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

        enum ParagraphKind { case text, heading, image, table }

        init(path: String, spineIndex: Int = 0, publication: EPUBPublication?, typesetting: EPUBTypesetting) {
            self.path = path
            self.spineIndex = spineIndex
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
            // 图片数：<img> / <image>，加上没有内嵌图片、自己画图形的 <svg>。
            let drawnSVGs = ((try? body.select("svg").array()) ?? []).filter { svg in
                ((try? svg.select("image, img").array().count) ?? 0) == 0
                    && ((try? svg.select("path, rect, circle, ellipse, line, polyline, polygon, text, use").array().count) ?? 0) > 0
            }
            let imageCount = ((try? body.select("img, image").array()) ?? []).count + drawnSVGs.count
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
            if typesetting.publisherStyles { pageBackground = pageBackgroundSpec(body: body) }
            visitChildren(of: body, style: style, depth: 0)
            endParagraph()
            if output.length == 0 {
                appendText(title.isEmpty ? " " : title, style: style)
                endParagraph()
            }
            // 去掉结尾多余的换行
            trimTrailingNewlines()
            // 替换净化（整章纯文字上匹配，保留格式）和编辑正文：锚点、分页点跟着换算。
            applyTextChanges()
            trimTrailingNewlines()
            if output.length == 0 {
                appendText(title.isEmpty ? " " : title, style: style)
                endParagraph()
                trimTrailingNewlines()
            }
            // 替换净化、编辑正文之后，块的范围按最终文字重新算（画边框、底色时用）。
            recomputeBoxRanges()
            // 正则高亮的字体 / 字号：分页前改好，分页按新字号算。
            typesetting.attributeTransform?.apply(output)
            if !typesetting.vertical { EPUBCJKRules.compressPunctuation(in: output, letterSpacing: typesetting.letterSpacing) }
            if !typesetting.vertical { reserveInlinePadding() }
        }

        /// 带内边距的行内色块（「第1章」序号）：左右内边距在排版里留出位置（前一个字和这段最后一个字各加字距），
        /// 色块不再压到旁边的字上。只改字宽，不改文字。
        private func reserveInlinePadding() {
            guard output.length > 0 else { return }
            let text = output.mutableString
            var spans: [(NSRange, CGFloat)] = []
            output.enumerateAttribute(EPUBAttribute.inlineBox, in: NSRange(location: 0, length: output.length), options: []) { value, range, _ in
                if let box = value as? EPUBInlineBox, box.paddingX > 0.3, range.length > 0 { spans.append((range, box.paddingX)) }
            }
            func addKern(_ amount: CGFloat, at index: Int) {
                guard index >= 0, index < output.length, text.character(at: index) != 10 else { return }
                let existing = (output.attribute(EPUBAttribute.kern, at: index, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
                output.addAttribute(EPUBAttribute.kern, value: NSNumber(value: existing + Double(amount)), range: NSRange(location: index, length: 1))
            }
            for (range, padding) in spans {
                addKern(padding, at: range.location - 1)
                addKern(padding, at: NSMaxRange(range) - 1)
            }
        }

        func result() -> NSAttributedString { output.copy() as? NSAttributedString ?? NSAttributedString() }

        private func trimTrailingNewlines() {
            while output.length > 0, output.mutableString.character(at: output.length - 1) == 0x0A {
                output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
            }
        }

        /// 替换净化 + 编辑正文：在整章文字上改，记下偏移变化，锚点和强制分页点换算到新文字。
        /// 编辑正文按「替换净化之前」的文字记位置（新版本保存的改动），先套用；之后再跑替换净化，
        /// 所以净化规则改了、编辑处前后的文字变了，编辑也不会失效。旧版本按显示文字记的改动仍在净化之后套用。
        private func applyTextChanges() {
            guard let transform = typesetting.textTransform, output.length > 0 else { return }
            var passes: [[EPUBOffsetMap.Edit]] = []
            var lateGroups: [[EPUBTextEdit]] = []
            // 编辑过的文字是用户改定的：之后的替换净化不再改动它（规则匹配到这些位置时跳过）。
            var protected: [NSRange] = []
            for group in transform.edits[path] ?? [] {
                let anchored = group.filter(\.anchoredToSource)
                let legacy = group.filter { !$0.anchoredToSource }
                if !anchored.isEmpty {
                    let result = EPUBTextDiff.applyCounting(anchored, to: output)
                    if !result.pass.isEmpty {
                        let map = EPUBOffsetMap(passes: [result.pass])
                        protected = protected.map { map.forwardRange($0) } + result.ranges
                        passes.append(result.pass)
                    }
                    unappliedEdits += result.missed
                }
                if !legacy.isEmpty { lateGroups.append(legacy) }
            }
            let baseText = output.string
            let editPassCount = passes.count
            if let replacer = transform.replacer {
                passes += replacer.apply(to: output, title: title, path: path, spineIndex: spineIndex, protected: protected)
            }
            for group in lateGroups {
                let result = EPUBTextDiff.applyCounting(group, to: output)
                _ = result.ranges
                if !result.pass.isEmpty { passes.append(result.pass) }
                unappliedEdits += result.missed
            }
            let laterPasses = Array(passes[editPassCount...])
            if !laterPasses.isEmpty {
                editBaseText = baseText
                editBaseMap = EPUBOffsetMap(passes: laterPasses)
            }
            offsetMap = EPUBOffsetMap(passes: passes)
            guard !offsetMap.isIdentity else { return }
            let map = offsetMap
            anchors = anchors.mapValues { map.forward($0) }
            breaks = Set(breaks.map { map.forward($0) })
        }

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

        /// 有文字的页面：body / html 上的背景图（不是整页铺满的卷首图），连同位置和大小。
        private func pageBackgroundSpec(body: Element) -> EPUBPageBackground? {
            var candidates: [Element] = [body]
            if let html = body.parent() { candidates.append(html) }
            for element in candidates {
                let tag = element.tagName().lowercased()
                let declarations = declarations(for: element, tag: tag)
                let shorthand = declarations["background"] ?? ""
                let value = declarations["background-image"] ?? shorthand
                guard let href = EPUBStyleSheet.urls(in: value).first,
                      let ref = (element.hasAttr("style") ? nil : sheetBasePath.flatMap { EPUBPublication.resolve(href, relativeTo: $0) })
                        ?? EPUBPublication.resolve(href, relativeTo: path)
                else { continue }
                guard publication == nil || publication!.contains(ref.path) else { continue }
                // 位置：background-position，或 background 简写里的 left / right / top / bottom / center / 百分比。
                let positionText = (declarations["background-position"] ?? Self.removingURLs(shorthand)).lowercased()
                let position = Self.backgroundPosition(positionText)
                let repeatText = (declarations["background-repeat"] ?? shorthand).lowercased()
                let repeats = !(repeatText.contains("no-repeat")) && declarations["background-repeat"] != nil
                let sizeText = (declarations["background-size"] ?? "").lowercased().trimmingCharacters(in: .whitespaces)
                var widthFraction: CGFloat?
                var heightFraction: CGFloat?
                let parts = sizeText.split(whereSeparator: \.isWhitespace).map(String.init)
                func fraction(_ token: String?, total: Double) -> CGFloat? {
                    guard let token, token != "auto" else { return nil }
                    if token.hasSuffix("%"), let number = Double(token.dropLast()) { return CGFloat(min(max(number, 1), 400) / 100) }
                    if let em = EPUBCSSLength.em(token, fontSize: base), total > 0 {
                        let points = token.hasSuffix("px") ? em * 16 : em * base
                        return CGFloat(min(max(points / total, 0.01), 4))
                    }
                    return nil
                }
                if !sizeText.contains("cover"), !sizeText.contains("contain"), !parts.isEmpty {
                    widthFraction = fraction(parts.first, total: typesetting.pageWidth)
                    heightFraction = fraction(parts.count > 1 ? parts[1] : nil, total: typesetting.pageHeight)
                }
                return EPUBPageBackground(path: ref.path, alignX: position.x, alignY: position.y,
                                          cover: sizeText.contains("cover"), contain: sizeText.contains("contain"),
                                          widthFraction: widthFraction, heightFraction: heightFraction, repeats: repeats)
            }
            return nil
        }

        static func removingURLs(_ value: String) -> String {
            guard let expression = try? NSRegularExpression(pattern: #"url\([^)]*\)"#, options: [.caseInsensitive]) else { return value }
            return expression.stringByReplacingMatches(in: value, range: NSRange(location: 0, length: (value as NSString).length), withTemplate: " ")
        }

        /// background-position 的对齐位置（0～1）。只写一个方向时另一个方向居中（CSS 规定）。
        static func backgroundPosition(_ text: String) -> (x: CGFloat, y: CGFloat) {
            var x: CGFloat?
            var y: CGFloat?
            var numbers: [CGFloat] = []
            for token in text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init) {
                switch token {
                case "left": x = 0
                case "right": x = 1
                case "top": y = 0
                case "bottom": y = 1
                case "center": numbers.append(-1)
                default:
                    if token.hasSuffix("%"), let number = Double(token.dropLast()) { numbers.append(CGFloat(min(max(number, 0), 100) / 100)) }
                }
            }
            // 百分比、center 按书写顺序先给横向再给纵向。
            for number in numbers {
                if x == nil { x = number < 0 ? 0.5 : number } else if y == nil { y = number < 0 ? 0.5 : number }
            }
            if x == nil && y == nil { return (0, 0) }
            return (x ?? 0.5, y ?? 0.5)
        }

        /// 按空白拆开 CSS 值，括号里的空白不拆（rgba(0, 0, 0, 0.5)）。
        static func cssTokens(_ value: String) -> [String] {
            var tokens: [String] = []
            var current = ""
            var depth = 0
            for character in value {
                if character == "(" { depth += 1 }
                if character == ")" { depth = max(depth - 1, 0) }
                if character.isWhitespace && depth == 0 {
                    if !current.isEmpty { tokens.append(current); current = "" }
                } else {
                    current.append(character)
                }
            }
            if !current.isEmpty { tokens.append(current) }
            return tokens
        }

        /// 1～4 个值的简写按上、右、下、左展开。
        static func fourSides(_ values: [String]) -> [String] {
            switch values.count {
            case 0: return []
            case 1: return [values[0], values[0], values[0], values[0]]
            case 2: return [values[0], values[1], values[0], values[1]]
            case 3: return [values[0], values[1], values[2], values[1]]
            default: return Array(values.prefix(4))
            }
        }

        static let borderStyles: [String: Int] = ["solid": 0, "double": 1, "dotted": 2, "dashed": 3, "groove": 0, "ridge": 0,
                                                  "inset": 0, "outset": 0, "none": -1, "hidden": -1]

        /// CSS 长度换成 pt（px 按 1pt；em 按当前字号；thin / medium / thick）。
        func lengthPoints(_ token: String, fontSize: Double) -> Double? {
            let lower = token.lowercased()
            switch lower {
            case "thin": return 1
            case "medium": return 3
            case "thick": return 5
            default: break
            }
            if lower.hasSuffix("px"), let number = Double(lower.dropLast(2)) { return number }
            if lower.hasSuffix("pt"), let number = Double(lower.dropLast(2)) { return number * 4 / 3 }
            if lower.hasSuffix("%") { return nil }
            if let em = EPUBCSSLength.em(lower, fontSize: base) {
                return lower.hasSuffix("em") || lower.hasSuffix("ex") || lower.hasSuffix("ch") ? em * fontSize : em * 16
            }
            return nil
        }

        /// 书里 CSS 的四条边框（上、右、下、左）；没有边框的边为 nil。
        func borderSides(_ declarations: [String: String], fontSize: Double) -> [EPUBBorderSide?] {
            var widths: [Double?] = [nil, nil, nil, nil]
            var styles: [Int?] = [nil, nil, nil, nil]
            var colors: [String?] = [nil, nil, nil, nil]
            func absorb(_ value: String, sides: [Int]) {
                for token in Self.cssTokens(value) {
                    let lower = token.lowercased()
                    if let style = Self.borderStyles[lower] {
                        for side in sides { styles[side] = style }
                    } else if let width = lengthPoints(lower, fontSize: fontSize) {
                        for side in sides { widths[side] = width }
                    } else {
                        for side in sides { colors[side] = token }
                    }
                }
            }
            let names = ["top", "right", "bottom", "left"]
            if let value = declarations["border"] { absorb(value, sides: [0, 1, 2, 3]) }
            for (index, name) in names.enumerated() {
                if let value = declarations["border-\(name)"] { absorb(value, sides: [index]) }
            }
            if let value = declarations["border-width"] {
                for (index, token) in Self.fourSides(Self.cssTokens(value)).enumerated() { widths[index] = lengthPoints(token, fontSize: fontSize) ?? 0 }
            }
            if let value = declarations["border-style"] {
                for (index, token) in Self.fourSides(Self.cssTokens(value)).enumerated() { styles[index] = Self.borderStyles[token.lowercased()] ?? 0 }
            }
            if let value = declarations["border-color"] {
                for (index, token) in Self.fourSides(Self.cssTokens(value)).enumerated() { colors[index] = token }
            }
            for (index, name) in names.enumerated() {
                if let value = declarations["border-\(name)-width"] { widths[index] = lengthPoints(value, fontSize: fontSize) ?? 0 }
                if let value = declarations["border-\(name)-style"] { styles[index] = Self.borderStyles[value.lowercased()] ?? 0 }
                if let value = declarations["border-\(name)-color"] { colors[index] = value }
            }
            return (0..<4).map { (index: Int) -> EPUBBorderSide? in
                // 没写样式的边框不画（CSS 默认 border-style: none）。
                guard let style = styles[index], style >= 0 else { return nil }
                let width = widths[index] ?? 3
                guard width > 0.05 else { return nil }
                return EPUBBorderSide(width: CGFloat(min(width, 40)), style: style, color: colors[index].flatMap { Self.exactColor($0) })
            }
        }

        /// 块级元素的盒子：有边框或（非中性色的）底色才需要画。竖排不画（整页 CTFrameDraw，没有逐行位置）。
        private func blockBox(_ declarations: [String: String], scale: Double, left: Double, right: Double) -> EPUBBlockBox? {
            guard typesetting.publisherStyles, !typesetting.vertical else { return nil }
            let fontSize = base * scale
            let sides = borderSides(declarations, fontSize: fontSize)
            var background: CGColor?
            if let value = declarations["background-color"] {
                background = Self.color(value)
            } else if let shorthand = declarations["background"] {
                background = Self.cssTokens(Self.removingURLs(shorthand)).lazy.compactMap { Self.color($0) }.first
            }
            guard sides.contains(where: { $0 != nil }) || background != nil else { return nil }
            let radius = declarations["border-radius"].flatMap { Self.cssTokens($0).first }.flatMap { lengthPoints($0, fontSize: fontSize) } ?? 0
            return EPUBBlockBox(depth: boxDepth, left: CGFloat(left), right: CGFloat(right),
                                paddingTop: CGFloat(margin(declarations["padding-top"], scale: scale)),
                                paddingBottom: CGFloat(margin(declarations["padding-bottom"], scale: scale)),
                                top: sides[0], bottom: sides[2], leftSide: sides[3], rightSide: sides[1],
                                background: background, cornerRadius: CGFloat(min(radius, 30)))
        }

        /// 给 range 里的字挂上块盒子（已有的盒子保留，外层的后挂上）。
        private func attach(_ box: EPUBBlockBox, range: NSRange) {
            guard range.length > 0 else { return }
            var pieces: [(NSRange, [EPUBBlockBox])] = []
            output.enumerateAttribute(EPUBAttribute.blocks, in: range, options: []) { value, subrange, _ in
                pieces.append((subrange, (value as? [EPUBBlockBox]) ?? []))
            }
            for (subrange, existing) in pieces { output.addAttribute(EPUBAttribute.blocks, value: existing + [box], range: subrange) }
        }

        private func recomputeBoxRanges() {
            guard output.length > 0 else { return }
            var ranges: [ObjectIdentifier: (EPUBBlockBox, NSRange)] = [:]
            output.enumerateAttribute(EPUBAttribute.blocks, in: NSRange(location: 0, length: output.length), options: []) { value, range, _ in
                guard let boxes = value as? [EPUBBlockBox] else { return }
                for box in boxes {
                    let key = ObjectIdentifier(box)
                    if let existing = ranges[key] { ranges[key] = (box, NSUnionRange(existing.1, range)) } else { ranges[key] = (box, range) }
                }
            }
            for (box, range) in ranges.values { box.range = range }
        }

        /// <hr> 的线：border-top（或其他边框）优先，其次 background-color + height（hr { border: 0; background: #ccc; height: 1px }）。
        private func horizontalRule(_ declarations: [String: String], style: Style) -> EPUBRule {
            let fontSize = base * style.scale
            var side = EPUBBorderSide(width: 1, style: 0, color: nil)
            if typesetting.publisherStyles {
                let sides = borderSides(declarations, fontSize: fontSize)
                if let found = sides[0] ?? sides[2] {
                    side = found
                } else if let value = declarations["background-color"] ?? declarations["background"].flatMap({ Self.removingURLs($0) }),
                          let color = Self.cssTokens(value).lazy.compactMap({ Self.color($0) }).first {
                    let height = declarations["height"].flatMap { lengthPoints($0, fontSize: fontSize) } ?? 1
                    side = EPUBBorderSide(width: CGFloat(min(max(height, 0.5), 12)), style: 0, color: color)
                } else if let value = declarations["color"], let color = Self.color(value) {
                    side = EPUBBorderSide(width: 1, style: 0, color: color)
                }
            }
            var left = style.leftPt + margin(declarations["margin-left"], scale: style.scale)
            var right = style.rightPt + margin(declarations["margin-right"], scale: style.scale)
            if typesetting.publisherStyles, let width = declarations["width"]?.lowercased(), width.hasSuffix("%"),
               let number = Double(width.dropLast()), number > 0, number < 100 {
                let available = typesetting.pageWidth - left - right
                let shrink = available * (1 - number / 100) / 2
                left += shrink
                right += shrink
            }
            return EPUBRule(side: side, left: CGFloat(max(left, 0)), right: CGFloat(max(right, 0)))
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
            // 阅读设置「章节标题样式」覆盖书里 h1～h3 的样式（字号、加粗、颜色、对齐）。
            let overridesHeading = typesetting.headingStyle != nil && ["h1", "h2", "h3"].contains(tag)
            if overridesHeading, let heading = typesetting.headingStyle {
                child.scale = max(base + heading.sizeDelta, 5) / base
                child.bold = heading.bold
                if let color = heading.cgColor { child.color = color }
                child.alignment = heading.alignment == 1 ? .center : .left
                child.indentEm = 0
            }

            recordAnchor(element)
            let breakBefore = ["page-break-before", "break-before"].contains { key in
                guard let value = declarations[key]?.lowercased() else { return false }
                return ["always", "page", "left", "right", "recto", "verso"].contains(value)
            }
            let breakAfter = ["page-break-after", "break-after"].contains { key in
                guard let value = declarations[key]?.lowercased() else { return false }
                return ["always", "page", "left", "right", "recto", "verso"].contains(value)
            }

            if tag == "math" || tag.hasSuffix(":math") {
                handleMath(element, style: child)
                return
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
                } else {
                    // 直接写在正文里的矢量图（花饰、分隔线、简单插图）：按图片排，绘制时画成位图。
                    handleInlineSVG(element, style: child, declarations: declarations, displayBlock: display == .block)
                }
                return
            case "table":
                handleTable(element, style: child, declarations: declarations, depth: depth)
                return
            case "ruby":
                handleRuby(element, style: child)
                return
            case "hr":
                endParagraph()
                pendingMargin = max(pendingMargin, margin(declarations["margin-top"], scale: child.scale))
                var line = child
                line.alignment = .center
                line.indentEm = 0
                beginParagraph(style: line, kind: .heading)
                // 文字仍是「―――」（位置、朗读不变）；横排绘制时画成贯穿整行的线（书里的颜色、粗细、点线 / 实线）。
                var attributes = textAttributes(line)
                attributes[EPUBAttribute.rule] = horizontalRule(declarations, style: child)
                output.append(NSAttributedString(string: "\u{2015}\u{2015}\u{2015}", attributes: attributes))
                endParagraph()
                pendingMargin = max(pendingMargin, margin(declarations["margin-bottom"], scale: child.scale))
                return
            default:
                break
            }

            if display == .block || display == .listItem {
                endParagraph()
                if overridesHeading, let heading = typesetting.headingStyle {
                    pendingMargin = max(pendingMargin, heading.topSpacing)
                } else {
                    pendingMargin = max(pendingMargin, margin(declarations["margin-top"], scale: child.scale))
                }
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
                let marginLeft = margin(declarations["margin-left"], scale: child.scale)
                let marginRight = margin(declarations["margin-right"], scale: child.scale)
                // 有边框 / 底色的块：盒子从外边距里面开始，文字再往里让出边框和内边距。
                let box = blockBox(declarations, scale: child.scale, left: style.leftPt + marginLeft, right: style.rightPt + marginRight)
                blockStyle.leftPt += marginLeft + margin(declarations["padding-left"], scale: child.scale)
                blockStyle.rightPt += marginRight + margin(declarations["padding-right"], scale: child.scale)
                if let box {
                    blockStyle.leftPt += Double(box.leftSide?.width ?? 0)
                    blockStyle.rightPt += Double(box.rightSide?.width ?? 0)
                    // 盒子外面的外边距、上边框和上内边距锁定下来；里面第一个子元素的上外边距另算，加在内边距里面，
                    // 不再和外面的外边距取较大值（以前边框会贴着文字，多出的空白跑到盒子外面）。
                    lockedSpacing += pendingMargin + Double(box.paddingTop + (box.top?.width ?? 0))
                    pendingMargin = 0
                    openBoxes.append((lockedSpacing, nil))
                    boxDepth += 1
                }
                let boxStart = output.length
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
                if let box {
                    boxDepth -= 1
                    let opened = openBoxes.popLast()
                    // 盒子里最后一个子元素的下外边距留在内边距里面，边框画在它外面。
                    let innerBottom = pendingMargin
                    box.paddingTop += CGFloat(opened?.innerTop ?? 0)
                    box.paddingBottom += CGFloat(innerBottom)
                    attach(box, range: NSRange(location: boxStart, length: output.length - boxStart))
                    // 下内边距和下边框占的高度锁定下来，盒子自己的下外边距再和下一段的上外边距合并。
                    lockedSpacing += Double(box.paddingBottom + (box.bottom?.width ?? 0))
                    pendingMargin = 0
                }
                if overridesHeading, let heading = typesetting.headingStyle {
                    pendingMargin = max(pendingMargin, heading.bottomSpacing)
                } else {
                    pendingMargin = max(pendingMargin, margin(declarations["margin-bottom"], scale: child.scale))
                }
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
            // 逻辑属性（margin-inline-start…）换成对应的物理方向（横排、从左到右）。
            for (logical, physical) in Self.logicalProperties {
                guard let value = result[logical] else { continue }
                if let existing = result[physical], !["0", "0px", "0em", "0pt", "0%"].contains(existing.lowercased()) { continue }
                result[physical] = value
            }
            return result
        }

        static let logicalProperties: [(String, String)] = [
            ("margin-inline-start", "margin-left"), ("margin-inline-end", "margin-right"),
            ("padding-inline-start", "padding-left"), ("padding-inline-end", "padding-right"),
            ("margin-block-start", "margin-top"), ("margin-block-end", "margin-bottom"),
            ("padding-block-start", "padding-top"), ("padding-block-end", "padding-bottom"),
            ("-webkit-margin-start", "margin-left"), ("-webkit-margin-end", "margin-right"),
            ("-webkit-margin-before", "margin-top"), ("-webkit-margin-after", "margin-bottom")
        ]

        static func defaults(_ tag: String) -> [String: String] {
            switch tag {
            case "h1": return ["font-size": "1.5em", "font-weight": "bold", "margin-top": "0.6em", "margin-bottom": "0.6em", "text-align": "center"]
            case "h2": return ["font-size": "1.32em", "font-weight": "bold", "margin-top": "0.6em", "margin-bottom": "0.5em", "text-align": "center"]
            case "h3": return ["font-size": "1.17em", "font-weight": "bold", "margin-top": "0.5em", "margin-bottom": "0.4em"]
            case "h4": return ["font-size": "1.05em", "font-weight": "bold", "margin-top": "0.4em", "margin-bottom": "0.3em"]
            case "h5", "h6": return ["font-weight": "bold", "margin-top": "0.3em", "margin-bottom": "0.3em"]
            case "b", "strong": return ["font-weight": "bold"]
            case "th": return ["font-weight": "bold", "text-align": "center"]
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
                if let kind = Self.decorationStyle(declarations["text-decoration-style"]?.lowercased() ?? decoration) { style.decorationStyle = kind }
            } else if let kind = Self.decorationStyle(declarations["text-decoration-style"]?.lowercased()) {
                style.decorationStyle = kind
            }
            if let emphasis = Self.emphasisMark(declarations, vertical: typesetting.vertical) {
                style.emphasis = emphasis.isEmpty ? nil : emphasis
                let position = (declarations["text-emphasis-position"] ?? declarations["-webkit-text-emphasis-position"] ?? "").lowercased()
                // 中文书的着重号习惯放在字下面；没写位置时横排放下面（CSS 对 zh 的建议），竖排放右边。
                style.emphasisUnder = position.isEmpty ? !typesetting.vertical : position.contains("under") || position.contains("left")
            }
            if typesetting.publisherStyles, !Self.blockTags.contains(tag),
               let value = declarations["background-color"] ?? declarations["background"].flatMap({ $0.contains("url(") ? nil : $0 }) {
                // 行内文字的底色（着重、批注、章节序号的色块）：接近黑白的底色交给主题，不画。
                style.background = Self.cssTokens(value).lazy.compactMap { Self.color($0) }.first
                if style.background != nil {
                    let fontSize = base * style.scale
                    let padX = max(margin(declarations["padding-left"], scale: style.scale), margin(declarations["padding-right"], scale: style.scale))
                    let padY = max(margin(declarations["padding-top"], scale: style.scale), margin(declarations["padding-bottom"], scale: style.scale))
                    let radius = declarations["border-radius"].flatMap { Self.cssTokens($0).first }.flatMap { lengthPoints($0, fontSize: fontSize) } ?? 0
                    style.inlineBox = EPUBInlineBox(paddingX: CGFloat(min(padX, fontSize)), paddingY: CGFloat(min(padY, fontSize * 0.6)),
                                                    cornerRadius: CGFloat(min(radius, fontSize / 2)))
                    // 色块上的字：书里写的白字 / 黑字按原样画（交给主题的话，白字会变成深色，看不清）。
                    if let color = declarations["color"], Self.color(color) == nil, let exact = Self.exactColor(color) {
                        style.color = exact
                    }
                }
            }
            if let vertical = declarations["vertical-align"]?.lowercased() {
                style.superscript = vertical == "super" || vertical == "top" ? 1 : (vertical == "sub" || vertical == "bottom" ? -1 : 0)
            }
            if let white = declarations["white-space"]?.lowercased() {
                style.preformatted = white.hasPrefix("pre")
            }
        }

        /// text-decoration-style（或 text-decoration 简写里的样式词）。
        static func decorationStyle(_ value: String?) -> Int? {
            guard let value, !value.isEmpty else { return nil }
            if value.contains("double") { return 1 }
            if value.contains("dotted") { return 2 }
            if value.contains("dashed") { return 3 }
            if value.contains("wavy") { return 4 }
            if value.contains("solid") { return 0 }
            return nil
        }

        /// CSS text-emphasis / text-emphasis-style（含 -webkit- 前缀）对应的着重号；"" 表示 none；nil 表示没写。
        static func emphasisMark(_ declarations: [String: String], vertical: Bool) -> String? {
            guard let raw = declarations["text-emphasis-style"] ?? declarations["-webkit-text-emphasis-style"]
                    ?? declarations["text-emphasis"] ?? declarations["-webkit-text-emphasis"] else { return nil }
            let value = raw.trimmingCharacters(in: .whitespaces)
            let lower = value.lowercased()
            if lower.hasPrefix("none") || lower == "initial" || lower == "unset" { return "" }
            // 引号里的自定义字符。
            if let quote = value.first(where: { $0 == "\"" || $0 == "'" }),
               let start = value.firstIndex(of: quote), let end = value[value.index(after: start)...].firstIndex(of: quote),
               value.index(after: start) < end {
                return String(value[value.index(after: start)..<end].prefix(1))
            }
            let open = lower.contains("open")
            if lower.contains("sesame") { return open ? "﹆" : "﹅" }
            if lower.contains("double-circle") { return open ? "◎" : "◉" }
            if lower.contains("triangle") { return open ? "△" : "▲" }
            if lower.contains("circle") { return open ? "○" : "●" }
            if lower.contains("dot") { return open ? "◦" : "•" }
            if lower.contains("filled") || open { return vertical ? (open ? "﹆" : "﹅") : (open ? "◦" : "•") }
            return nil
        }

        /// CSS 颜色。接近黑色 / 白色的颜色不用（交给主题的文字颜色，夜间主题才看得清）。
        static func color(_ value: String) -> CGColor? {
            guard let (r, g, b, a) = rgba(value), a > 0.02 else { return nil }
            let luminance = 0.299 * r + 0.587 * g + 0.114 * b
            let saturation = max(r, g, b) - min(r, g, b)
            guard saturation > 0.18 || (luminance > 0.25 && luminance < 0.75) else { return nil }
            return CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)])
        }

        /// 书里写的颜色原样使用（包括黑白灰）：色块上的字这种必须和底色配套的地方用。
        static func exactColor(_ value: String) -> CGColor? {
            guard let (r, g, b, a) = rgba(value) else { return nil }
            return CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)])
        }

        /// 颜色值 → RGBA（0～1）：颜色名、#rgb / #rgba / #rrggbb / #rrggbbaa、rgb() / rgba()。
        static func rgba(_ value: String) -> (Double, Double, Double, Double)? {
            var text = value.trimmingCharacters(in: .whitespaces).lowercased()
            let named: [String: (Double, Double, Double)] = [
                "red": (1, 0, 0), "darkred": (0.55, 0, 0), "maroon": (0.5, 0, 0), "brown": (0.65, 0.16, 0.16),
                "blue": (0, 0, 1), "navy": (0, 0, 0.5), "green": (0, 0.5, 0), "teal": (0, 0.5, 0.5),
                "purple": (0.5, 0, 0.5), "orange": (1, 0.65, 0), "gray": (0.5, 0.5, 0.5), "grey": (0.5, 0.5, 0.5),
                "crimson": (0.86, 0.08, 0.24), "firebrick": (0.7, 0.13, 0.13), "darkblue": (0, 0, 0.55),
                "darkgreen": (0, 0.39, 0), "olive": (0.5, 0.5, 0), "chocolate": (0.82, 0.41, 0.12), "sienna": (0.63, 0.32, 0.18),
                "black": (0, 0, 0), "white": (1, 1, 1), "silver": (0.75, 0.75, 0.75), "gold": (1, 0.84, 0),
                "pink": (1, 0.75, 0.8), "yellow": (1, 1, 0), "lime": (0, 1, 0), "aqua": (0, 1, 1), "cyan": (0, 1, 1),
                "fuchsia": (1, 0, 1), "magenta": (1, 0, 1), "indigo": (0.29, 0, 0.51), "violet": (0.93, 0.51, 0.93),
                "tomato": (1, 0.39, 0.28), "coral": (1, 0.5, 0.31), "salmon": (0.98, 0.5, 0.45), "tan": (0.82, 0.71, 0.55),
                "darkgray": (0.66, 0.66, 0.66), "darkgrey": (0.66, 0.66, 0.66), "lightgray": (0.83, 0.83, 0.83),
                "lightgrey": (0.83, 0.83, 0.83), "dimgray": (0.41, 0.41, 0.41), "dimgrey": (0.41, 0.41, 0.41),
                "steelblue": (0.27, 0.51, 0.71), "royalblue": (0.25, 0.41, 0.88), "seagreen": (0.18, 0.55, 0.34),
                "darkorange": (1, 0.55, 0), "orangered": (1, 0.27, 0), "goldenrod": (0.85, 0.65, 0.13), "peru": (0.8, 0.52, 0.25)
            ]
            if let value = named[text] { return (value.0, value.1, value.2, 1) }
            if text == "transparent" { return (0, 0, 0, 0) }
            if text.hasPrefix("#") {
                text.removeFirst()
                if text.count == 3 || text.count == 4 { text = text.map { "\($0)\($0)" }.joined() }
                guard text.count >= 6, let number = UInt32(text.prefix(6), radix: 16) else { return nil }
                var alpha = 1.0
                if text.count >= 8, let a = UInt32(text.dropFirst(6).prefix(2), radix: 16) { alpha = Double(a) / 255 }
                return (Double((number >> 16) & 0xFF) / 255, Double((number >> 8) & 0xFF) / 255, Double(number & 0xFF) / 255, alpha)
            }
            if text.hasPrefix("rgb") {
                let numbers = text.drop { $0 != "(" }.dropFirst().prefix { $0 != ")" }
                    .split(whereSeparator: { $0 == "," || $0 == "/" || $0 == " " }).map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                guard numbers.count >= 3 else { return nil }
                func channel(_ value: String) -> Double {
                    value.hasSuffix("%") ? (Double(value.dropLast()) ?? 0) / 100 : (Double(value) ?? 0) / 255
                }
                var alpha = 1.0
                if numbers.count >= 4 {
                    let raw = numbers[3]
                    alpha = raw.hasSuffix("%") ? (Double(raw.dropLast()) ?? 100) / 100 : (Double(raw) ?? 1)
                }
                return (min(max(channel(numbers[0]), 0), 1), min(max(channel(numbers[1]), 0), 1),
                        min(max(channel(numbers[2]), 0), 1), min(max(alpha, 0), 1))
            }
            return nil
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
            if (style.underline || style.strike), style.decorationStyle != 0 {
                attributes[EPUBAttribute.decorationStyle] = NSNumber(value: style.decorationStyle)
            }
            if style.bold || typesetting.boldText, let ctFont = attributes[EPUBAttribute.font],
               !CTFontGetSymbolicTraits(ctFont as! CTFont).contains(.traitBold) {
                if typesetting.vertical {
                    // 竖排整页用 CTFrameDraw 画：用「填充 + 描边」加粗字形（描边宽度是字号的百分比，不改变排版）。
                    attributes[EPUBAttribute.strokeWidth] = NSNumber(value: -3.2)
                } else {
                    // 字体没有粗体字形（导入的单字重字体、书里的子集字体）：画两遍模拟粗体。
                    attributes[EPUBAttribute.syntheticBold] = NSNumber(value: Double(CTFontGetSize(ctFont as! CTFont)) * 0.045)
                }
            }
            if let background = style.background {
                attributes[EPUBAttribute.background] = background
                if let inlineBox = style.inlineBox { attributes[EPUBAttribute.inlineBox] = inlineBox }
            }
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
            // 开着的盒子里出现的第一段：记下盒子内边距到这段文字之间的那段外边距。
            let total = lockedSpacing + (paragraphKind == .image ? min(pendingMargin, 8) : pendingMargin)
            for index in openBoxes.indices where openBoxes[index].innerTop == nil {
                openBoxes[index].innerTop = max(total - openBoxes[index].lockedAtOpen, 0)
            }
            pendingMargin = 0
            lockedSpacing = 0
            lastWasSpace = true
        }

        private func makeParagraphStyle() -> CTParagraphStyle {
            let style = paragraphStyle
            let fontSize = base * style.scale
            var alignment: CTTextAlignment
            var indent: Double = 0
            switch paragraphKind {
            case .table:
                alignment = .left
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
            var lineSpacing = paragraphKind == .image || paragraphKind == .table ? 0 : typesetting.lineSpacing
            if paragraphHasRuby { lineSpacing += fontSize * 0.45 }
            let before = lockedSpacing + (paragraphKind == .image ? min(pendingMargin, 8) : pendingMargin)
            var after = paragraphKind == .image ? 4 : typesetting.paragraphSpacing
            // 表格的行紧挨着（网格线连成一片），最后一行之后才留段距。
            if paragraphKind == .table { after = tableRowIsLast ? max(typesetting.paragraphSpacing, 6) : 0 }
            return EPUBContentBuilder.paragraphStyle(
                alignment: alignment, firstIndent: CGFloat(indent + style.leftPt), headIndent: CGFloat(style.leftPt),
                tailIndent: CGFloat(style.rightPt), lineSpacing: CGFloat(lineSpacing),
                spacingBefore: CGFloat(before), spacingAfter: CGFloat(after)
            )
        }

        // MARK: 文字

        private func appendText(_ source: String, style: Style) {
            let raw = typesetting.textTransform?.applyNode(source) ?? source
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
            if let mark = style.emphasis {
                output.append(emphasized(text, mark: mark, under: style.emphasisUnder, attributes: textAttributes(style)))
            } else {
                output.append(NSAttributedString(string: text, attributes: textAttributes(style)))
            }
            lastWasSpace = text.hasSuffix(" ")
        }

        /// 着重号（CSS text-emphasis）：每个字（不含空白、标点）挂一个只有着重号的注音，
        /// CoreText 负责摆位置、给有着重号的行留出空间，横排、竖排都能画（参考 Yuedu-reader 的做法，自行实现）。
        private func emphasized(_ text: String, mark: String, under: Bool, attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
            let result = NSMutableAttributedString(string: text, attributes: attributes)
            let key = "\(mark)|\(under)"
            if emphasisAnnotations[key] == nil {
                let rubyAttributes = [kCTRubyAnnotationSizeFactorAttributeName: NSNumber(value: 0.5)] as CFDictionary
                let position: CTRubyPosition = under ? .after : .before
                emphasisAnnotations[key] = (0..<2).map { _ in
                    CTRubyAnnotationCreateWithAttributes(.center, .none, position, mark as CFString, rubyAttributes)
                }
            }
            guard let pair = emphasisAnnotations[key], pair.count == 2 else { return result }
            let skip = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
                .union(CharacterSet(charactersIn: "\u{3000}\u{00A0}\u{FFFC}"))
            let ns = text as NSString
            var toggle = false
            var marked = false
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byComposedCharacterSequences) { substring, range, _, _ in
                guard let substring, substring.unicodeScalars.contains(where: { !skip.contains($0) }) else { return }
                result.addAttribute(EPUBAttribute.ruby, value: toggle ? pair[1] : pair[0], range: range)
                toggle.toggle()
                marked = true
            }
            if marked { paragraphHasRuby = true }
            return result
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

        // MARK: 数学公式（MathML）

        /// MathML 公式排成带格式的文字：变量斜体、上下标用上标 / 下标字形，分数写成 a/b（复杂的加括号），
        /// 根号 √(…)、上方的重音符（向量箭头、横线、帽子）用组合字符，矩阵写成 [a b; c d]。
        /// display="block" 的公式单独居中成段。没有 MathML 结构、只有 alttext 时显示 alttext。
        private func handleMath(_ element: Element, style: Style) {
            let display = ((try? element.attr("display")) ?? "").lowercased()
            let block = display == "block" || ((try? element.attr("mode")) ?? "").lowercased() == "display"
            var mathStyle = style
            mathStyle.emphasis = nil
            if block {
                endParagraph()
                mathStyle.alignment = .center
                mathStyle.indentEm = 0
                beginParagraph(style: mathStyle, kind: .text)
            } else {
                ensureParagraph(style: style)
                if !lastWasSpace, output.length > paragraphStart { appendRaw(" ", style: style) }
            }
            let start = output.length
            emitMath(element, style: mathStyle, depth: 0)
            if output.length == start {
                let alt = ((try? element.attr("alttext")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !alt.isEmpty { appendRaw(alt, style: mathStyle) }
            }
            if block {
                endParagraph()
            } else {
                appendRaw(" ", style: style)
                lastWasSpace = true
            }
        }

        static func mathTag(_ element: Element) -> String {
            var tag = element.tagName().lowercased()
            if let colon = tag.lastIndex(of: ":") { tag = String(tag[tag.index(after: colon)...]) }
            return tag
        }

        static func mathText(_ element: Element) -> String {
            ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// 分子、分母、根号里是多个字的式子时要加括号。
        static func mathNeedsParens(_ element: Element) -> Bool {
            let tag = mathTag(element)
            let text = mathText(element)
            if text.count <= 1 || Double(text) != nil { return false }
            if ["mi", "mn", "mtext", "msqrt", "mfenced"].contains(tag) { return false }
            let children = element.children().array()
            if ["mrow", "mstyle"].contains(tag), children.count == 1 { return mathNeedsParens(children[0]) }
            if ["msup", "msub", "msubsup"].contains(tag), let first = children.first { return mathNeedsParens(first) }
            return true
        }

        /// 上方 / 下方的重音符对应的组合字符。
        static func combiningAccent(_ mark: String) -> String? {
            switch mark {
            case "¯", "‾", "_", "\u{0305}", "―", "–": return "\u{0305}"
            case "^", "ˆ", "\u{0302}": return "\u{0302}"
            case "~", "˜", "\u{0303}": return "\u{0303}"
            case "→", "⃗", "\u{20D7}", "⟶": return "\u{20D7}"
            case "˙", ".", "\u{0307}": return "\u{0307}"
            case "¨", "\u{0308}", "..": return "\u{0308}"
            case "ˇ", "\u{030C}": return "\u{030C}"
            default: return nil
            }
        }

        private func emitMath(_ node: Node, style: Style, depth: Int) {
            guard depth < 48 else { return }
            if let text = node as? TextNode {
                let value = text.getWholeText().trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { appendRaw(value, style: style) }
                return
            }
            guard let element = node as? Element else { return }
            let tag = Self.mathTag(element)
            let kids = element.children().array()
            var raised = style
            raised.superscript = 1
            var lowered = style
            lowered.superscript = -1
            func group(_ child: Element, _ childStyle: Style) {
                if Self.mathNeedsParens(child) {
                    appendRaw("(", style: childStyle)
                    emitMath(child, style: childStyle, depth: depth + 1)
                    appendRaw(")", style: childStyle)
                } else {
                    emitMath(child, style: childStyle, depth: depth + 1)
                }
            }
            switch tag {
            case "mi":
                let value = Self.mathText(element)
                let variant = ((try? element.attr("mathvariant")) ?? "").lowercased()
                var own = style
                if variant.contains("bold") { own.bold = true }
                own.italic = variant.isEmpty ? value.count == 1 : variant.contains("italic")
                if !value.isEmpty { appendRaw(value, style: own) }
            case "mn", "mtext", "ms":
                let value = Self.mathText(element)
                if !value.isEmpty { appendRaw(value, style: style) }
            case "mo":
                var op = Self.mathText(element)
                if op == "-" { op = "−" }
                let spaced = ["=", "+", "−", "×", "÷", "<", ">", "≤", "≥", "≠", "≈", "≡", "→", "⇒", "⇔", "∈", "∉", "±", "∓", "∝", "≅", "⊂", "⊆", "∪", "∩"]
                if spaced.contains(op), style.superscript == 0 {
                    appendRaw(" \(op) ", style: style)
                } else if op == "," || op == ";" {
                    appendRaw(op + " ", style: style)
                } else if !op.isEmpty {
                    appendRaw(op, style: style)
                }
            case "mspace":
                appendRaw(" ", style: style)
            case "msup" where kids.count >= 2:
                group(kids[0], style)
                emitMath(kids[1], style: raised, depth: depth + 1)
            case "msub" where kids.count >= 2:
                group(kids[0], style)
                emitMath(kids[1], style: lowered, depth: depth + 1)
            case "msubsup" where kids.count >= 3:
                group(kids[0], style)
                emitMath(kids[1], style: lowered, depth: depth + 1)
                emitMath(kids[2], style: raised, depth: depth + 1)
            case "mover", "munder", "munderover":
                guard let base = kids.first else { return }
                if tag == "mover", kids.count >= 2, let accent = Self.combiningAccent(Self.mathText(kids[1])) {
                    let text = Self.mathText(base)
                    if text.count <= 2, !text.isEmpty {
                        var own = style
                        own.italic = Self.mathTag(base) == "mi" && text.count == 1
                        appendRaw(text + accent, style: own)
                        return
                    }
                }
                if tag == "munder", kids.count >= 2, let accent = Self.combiningAccent(Self.mathText(kids[1])), accent == "\u{0305}" {
                    let text = Self.mathText(base)
                    if text.count <= 2, !text.isEmpty {
                        appendRaw(text + "\u{0332}", style: style)
                        return
                    }
                }
                group(base, style)
                if tag == "munder" || tag == "munderover", kids.count >= 2 { emitMath(kids[1], style: lowered, depth: depth + 1) }
                if tag == "mover", kids.count >= 2 { emitMath(kids[1], style: raised, depth: depth + 1) }
                if tag == "munderover", kids.count >= 3 { emitMath(kids[2], style: raised, depth: depth + 1) }
            case "mfrac" where kids.count >= 2:
                group(kids[0], style)
                appendRaw("/", style: style)
                group(kids[1], style)
            case "msqrt":
                appendRaw("√", style: style)
                let inner = kids.count == 1 ? kids[0] : element
                if kids.count == 1 {
                    group(inner, style)
                } else {
                    appendRaw("(", style: style)
                    for child in kids { emitMath(child, style: style, depth: depth + 1) }
                    appendRaw(")", style: style)
                }
            case "mroot" where kids.count >= 2:
                emitMath(kids[1], style: raised, depth: depth + 1)
                appendRaw("√", style: style)
                group(kids[0], style)
            case "mfenced":
                let open = (try? element.attr("open")) ?? ""
                let close = (try? element.attr("close")) ?? ""
                let separators = Array(((try? element.attr("separators")) ?? ",").filter { !$0.isWhitespace })
                appendRaw(element.hasAttr("open") ? open : "(", style: style)
                for (index, child) in kids.enumerated() {
                    if index > 0 {
                        let separator = separators.isEmpty ? "" : String(separators[min(index - 1, separators.count - 1)])
                        if !separator.isEmpty { appendRaw(separator + " ", style: style) }
                    }
                    emitMath(child, style: style, depth: depth + 1)
                }
                appendRaw(element.hasAttr("close") ? close : ")", style: style)
            case "mtable":
                appendRaw("[", style: style)
                let rows = kids.filter { ["mtr", "mlabeledtr"].contains(Self.mathTag($0)) }
                for (rowIndex, row) in rows.enumerated() {
                    if rowIndex > 0 { appendRaw("; ", style: style) }
                    let cells = row.children().array().filter { Self.mathTag($0) == "mtd" }
                    for (cellIndex, cell) in cells.enumerated() {
                        if cellIndex > 0 { appendRaw("  ", style: style) }
                        emitMath(cell, style: style, depth: depth + 1)
                    }
                }
                appendRaw("]", style: style)
            case "mmultiscripts":
                guard let base = kids.first else { return }
                group(base, style)
                var index = 1
                while index + 1 < kids.count, Self.mathTag(kids[index]) != "mprescripts" {
                    if Self.mathTag(kids[index]) != "none" { emitMath(kids[index], style: lowered, depth: depth + 1) }
                    if Self.mathTag(kids[index + 1]) != "none" { emitMath(kids[index + 1], style: raised, depth: depth + 1) }
                    index += 2
                }
            case "semantics":
                if let first = kids.first(where: { !Self.mathTag($0).hasPrefix("annotation") }) { emitMath(first, style: style, depth: depth + 1) }
            case "annotation", "annotation-xml", "none", "mprescripts", "mphantom", "malignmark", "maligngroup":
                return
            default:
                // math、mrow、mstyle、mpadded、menclose、merror、maction 等：按顺序排子节点。
                for child in element.getChildNodes() { emitMath(child, style: style, depth: depth + 1) }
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
            placeImage(path: ref.path, natural: natural, svgSource: nil, alt: alt, style: style,
                       declarations: declarations, displayBlock: displayBlock)
        }

        /// 正文里的 <svg>：没有图形元素时跳过；有就记下源码，按 width / height / viewBox 的大小当图片排。
        private func handleInlineSVG(_ element: Element, style: Style, declarations: [String: String], displayBlock: Bool) {
            let drawable = (try? element.select("path, rect, circle, ellipse, line, polyline, polygon, text, use").array().count) ?? 0
            guard drawable > 0, let source = try? element.outerHtml(), source.utf8.count < 400_000 else { return }
            recordAnchor(element)
            let natural = EPUBSVGRenderer.intrinsicSize(source) ?? CGSize(width: 300, height: 150)
            inlineSVGCount += 1
            let key = "\(path)#svg-\(inlineSVGCount)"
            let alt = (try? element.select("title").first()?.text()) ?? ""
            placeImage(path: key, natural: natural, svgSource: source, alt: alt, style: style,
                       declarations: declarations, displayBlock: displayBlock)
        }

        // MARK: 表格

        private var tableRowIsLast = false

        /// 表格：每行排成一个占位字符（EPUBTableRow），单元格各自按书里的样式排好文字，按列宽画成网格；
        /// 列宽按单元格内容的自然宽度分配，放不下时按比例压缩、单元格内自动换行。
        /// 跨行（rowspan）的单元格占住下面几行的列、画满它跨的几行，连在一起的几行分页时不分开。
        /// 竖排时表格单独成页，按横排的网格排。
        private func handleTable(_ table: Element, style: Style, declarations: [String: String], depth: Int) {
            endParagraph()
            pendingMargin = max(pendingMargin, margin(declarations["margin-top"], scale: style.scale))
            var rows: [Element] = []
            var caption: Element?
            for child in table.children().array() {
                switch child.tagName().lowercased() {
                case "tr": rows.append(child)
                case "thead", "tbody", "tfoot":
                    rows += child.children().array().filter { $0.tagName().lowercased() == "tr" }
                case "caption": caption = child
                default: break
                }
            }
            // 表格里的锚点都指到表格开头。
            for element in ((try? table.select("[id], [name]").array()) ?? []) { recordAnchor(element) }
            if let caption { visit(caption, style: style, depth: depth + 1) }
            endParagraph()
            // 竖排：表格单独成页（前后分页），这几页按横排的网格排。
            if typesetting.vertical, output.length > 0 { breaks.insert(output.length) }
            defer { if typesetting.vertical { breaks.insert(output.length) } }
            let available = CGFloat(max(min(style.containerWidth > 0 ? style.containerWidth : typesetting.pageWidth, typesetting.pageWidth)
                                        - style.leftPt - style.rightPt, 40))
            let padding = CGFloat(max(base * 0.3, 3))
            let border = Self.tableHasBorder(table, declarations: declarations, sheet: typesetting.publisherStyles ? sheet : nil)

            struct RawCell {
                var text: NSAttributedString
                var span: Int
                var rowSpan: Int
                var header: Bool
                var background: CGColor?
                var natural: CGFloat
            }
            var grid: [[RawCell]] = []
            var cellTypesetting = typesetting
            cellTypesetting.indentEm = 0
            cellTypesetting.paragraphSpacing = 0
            cellTypesetting.lineSpacing = typesetting.lineSpacing * 0.4
            cellTypesetting.headingStyle = nil
            // 竖排时表格单独成页、按横排的网格画（单元格文字横排）。
            cellTypesetting.vertical = false
            let limitedRows = Array(rows.prefix(400))
            for row in limitedRows {
                let rowDeclarations = self.declarations(for: row, tag: "tr")
                var rowStyle = style
                apply(rowDeclarations, tag: "tr", to: &rowStyle)
                let rowBackground = typesetting.publisherStyles ? (rowDeclarations["background-color"] ?? rowDeclarations["background"]).flatMap { Self.color($0) } : nil
                var cells: [RawCell] = []
                for cell in row.children().array() where ["td", "th"].contains(cell.tagName().lowercased()) {
                    let tag = cell.tagName().lowercased()
                    let cellDeclarations = self.declarations(for: cell, tag: tag)
                    var cellStyle = rowStyle
                    apply(cellDeclarations, tag: tag, to: &cellStyle)
                    cellStyle.leftPt = 0
                    cellStyle.rightPt = 0
                    cellStyle.indentEm = 0
                    cellStyle.containerWidth = Double(available)
                    let sub = Builder(path: path, spineIndex: spineIndex, publication: publication, typesetting: cellTypesetting)
                    sub.sheet = sheet
                    sub.sheetBasePath = sheetBasePath
                    let text = sub.renderCell(cell, style: cellStyle, depth: depth + 1)
                    let span = min(max(Int((try? cell.attr("colspan")) ?? "") ?? 1, 1), 20)
                    // rowspan="0"：跨到表格结尾。
                    let rawRowSpan = Int(((try? cell.attr("rowspan")) ?? "").trimmingCharacters(in: .whitespaces)) ?? 1
                    let rowSpan = rawRowSpan == 0 ? 400 : min(max(rawRowSpan, 1), 400)
                    let background = typesetting.publisherStyles
                        ? (cellDeclarations["background-color"] ?? cellDeclarations["background"]).flatMap { Self.color($0) } ?? rowBackground
                        : nil
                    cells.append(RawCell(text: text, span: span, rowSpan: rowSpan, header: tag == "th", background: background,
                                         natural: Self.naturalWidth(text) + padding * 2))
                }
                grid.append(cells)
            }
            // 去掉结尾全空的行；中间的空行若被上面的跨行单元格盖住要保留（它占着一行的高度）。
            while let last = grid.last, last.isEmpty { grid.removeLast() }
            guard grid.contains(where: { !$0.isEmpty }) else {
                // 没有单元格的表格：按普通块排。
                visitChildren(of: table, style: style, depth: depth)
                endParagraph()
                return
            }
            // 摆位置：跨行单元格占住下面几行的列，下面的行跳过这些列（HTML 表格的占位规则）。
            struct Placed { var cell: RawCell; var column: Int; var rowSpan: Int }
            var placements: [[Placed]] = []
            var occupied: [Int: Int] = [:]   // 列 → 还要往下占几行（不含当前行）
            var columns = 1
            for (rowIndex, cells) in grid.enumerated() {
                var placed: [Placed] = []
                var column = 0
                var pending: [Int: Int] = [:]
                for cell in cells {
                    while (occupied[column] ?? 0) > 0 { column += 1 }
                    let rowSpan = min(cell.rowSpan, grid.count - rowIndex)
                    placed.append(Placed(cell: cell, column: column, rowSpan: rowSpan))
                    if rowSpan > 1 { for index in column..<(column + cell.span) { pending[index] = rowSpan - 1 } }
                    column += cell.span
                }
                columns = max(columns, column, (occupied.keys.max() ?? -1) + 1)
                for key in Array(occupied.keys) {
                    let left = (occupied[key] ?? 0) - 1
                    occupied[key] = left > 0 ? left : nil
                }
                for (key, value) in pending { occupied[key] = max(occupied[key] ?? 0, value) }
                placements.append(placed)
            }
            columns = min(columns, 40)
            var widths = [CGFloat](repeating: padding * 2 + CGFloat(base), count: columns)
            for row in placements {
                for item in row where item.cell.span == 1 && item.column < columns {
                    widths[item.column] = max(widths[item.column], item.cell.natural)
                }
            }
            // 跨列单元格放不下时，把差额平均加到它跨的列上。
            for row in placements {
                for item in row where item.cell.span > 1 && item.column < columns {
                    let end = min(item.column + item.cell.span, columns)
                    let current = widths[item.column..<end].reduce(0, +)
                    if item.cell.natural > current {
                        let extra = (item.cell.natural - current) / CGFloat(end - item.column)
                        for index in item.column..<end { widths[index] += extra }
                    }
                }
            }
            let total = widths.reduce(0, +)
            let minimum = min(padding * 2 + CGFloat(base) * 1.5, available / CGFloat(columns))
            if total <= available {
                // 放得下：多出的宽度按比例分给各列，表格铺满版心。
                widths = widths.map { $0 + (available - total) * $0 / max(total, 1) }
            } else {
                // 放不下：按自然宽度的比例压缩（每列至少一个半字宽），单元格内换行。
                widths = widths.map { max($0 * available / total, minimum) }
                let squeezed = widths.reduce(0, +)
                if squeezed > available { widths = widths.map { $0 * available / squeezed } }
            }
            func frame(_ item: Placed) -> (x: CGFloat, width: CGFloat) {
                let end = min(item.column + item.cell.span, columns)
                let start = min(item.column, columns)
                return (widths[0..<start].reduce(0, +), widths[start..<max(end, start)].reduce(0, +))
            }
            func textHeight(_ item: Placed) -> CGFloat {
                Self.suggestedHeight(item.cell.text, width: max(frame(item).width - padding * 2, 8)) + padding * 2
            }
            let pageLimit = CGFloat(typesetting.pageHeight) - 4
            // 行高：先按不跨行的单元格；跨行的单元格比它跨的几行加起来还高时，差额加到最后一行。
            var heights = placements.map { row -> CGFloat in
                row.filter { $0.rowSpan == 1 && $0.column < columns }.reduce(CGFloat(base) + padding * 2) { max($0, textHeight($1)) }
            }
            for (rowIndex, row) in placements.enumerated() {
                for item in row where item.rowSpan > 1 && item.column < columns {
                    let last = rowIndex + item.rowSpan - 1
                    let have = heights[rowIndex...last].reduce(0, +)
                    let need = textHeight(item)
                    if need > have { heights[last] += need - have }
                }
            }
            heights = heights.map { min($0, pageLimit) }
            // 跨行连在一起的几行是一组：整组不超过一页时分页不把它们分开，跨行的单元格画满整组；
            // 超过一页时跨行单元格只画在第一行里（退回不跨行）。
            var groupEnd = Array(placements.indices)
            var groupStart = Array(placements.indices)
            var cursor = 0
            while cursor < placements.count {
                var end = cursor
                var index = cursor
                while index <= end {
                    for item in placements[index] where item.column < columns { end = max(end, index + item.rowSpan - 1) }
                    index += 1
                }
                for member in cursor...end {
                    groupStart[member] = cursor
                    groupEnd[member] = end
                }
                cursor = end + 1
            }
            func groupFits(_ rowIndex: Int) -> Bool {
                heights[groupStart[rowIndex]...groupEnd[rowIndex]].reduce(0, +) <= pageLimit
            }
            // 每行底边被盖住的区间：往下跨行的单元格经过这条边。
            var gaps = [[CGRect]](repeating: [], count: placements.count)
            for (rowIndex, row) in placements.enumerated() where groupFits(rowIndex) {
                for item in row where item.rowSpan > 1 && item.column < columns {
                    let box = frame(item)
                    for covered in rowIndex..<(rowIndex + item.rowSpan - 1) {
                        gaps[covered].append(CGRect(x: box.x, y: 0, width: box.width, height: 0))
                    }
                }
            }
            let borderColor: CGColor? = border.color
            for (rowIndex, row) in placements.enumerated() {
                var placed: [EPUBTableRow.Cell] = []
                let height = min(max(heights[rowIndex], CGFloat(base) + padding * 2), pageLimit)
                let fits = groupFits(rowIndex)
                for item in row where item.column < columns {
                    let box = frame(item)
                    var cell = EPUBTableRow.Cell(text: item.cell.text, x: box.x, width: box.width, background: item.cell.background,
                                                 header: item.cell.header)
                    if item.rowSpan > 1, fits {
                        cell.rowSpan = item.rowSpan
                        cell.height = heights[rowIndex..<(rowIndex + item.rowSpan)].reduce(0, +)
                    } else {
                        cell.height = height
                    }
                    placed.append(cell)
                }
                let isGroupStart = groupStart[rowIndex] == rowIndex && groupEnd[rowIndex] > rowIndex && fits
                let groupHeight = isGroupStart ? heights[rowIndex...groupEnd[rowIndex]].reduce(0, +) : 0
                let tableRow = EPUBTableRow(cells: placed, width: available, height: height, padding: padding, bordered: border.drawn,
                                            borderColor: borderColor, isFirst: rowIndex == 0, isLast: rowIndex == placements.count - 1,
                                            groupHeight: groupHeight, bottomGaps: gaps[rowIndex])
                tableRowIsLast = rowIndex == placements.count - 1
                var rowStyle = style
                rowStyle.indentEm = 0
                beginParagraph(style: rowStyle, kind: .table)
                var attributes = textAttributes(style)
                attributes[EPUBAttribute.tableRow] = tableRow
                attributes[EPUBAttribute.verticalForms] = nil
                attributes[EPUBAttribute.strokeWidth] = nil
                if let delegate = EPUBContentBuilder.runDelegate(ascent: height, descent: 0, width: available) {
                    attributes[EPUBAttribute.runDelegate] = delegate
                }
                output.append(NSAttributedString(string: "\u{FFFC}", attributes: attributes))
                lastWasSpace = false
                endParagraph()
            }
            tableRowIsLast = false
            pendingMargin = max(pendingMargin, margin(declarations["margin-bottom"], scale: style.scale))
        }

        /// 单元格内容（子排版器用）：按单元格本身的样式排好，去掉结尾换行。
        func renderCell(_ cell: Element, style: Style, depth: Int) -> NSAttributedString {
            blockStyleStack.append(style)
            beginParagraph(style: style, kind: .text)
            visitChildren(of: cell, style: style, depth: depth)
            endParagraph()
            _ = blockStyleStack.popLast()
            trimTrailingNewlines()
            if output.length == 0 { output.append(NSAttributedString(string: " ", attributes: textAttributes(style))) }
            return result()
        }

        /// 书里的表格是否有边框（border 属性、table / td 的 CSS border）；没有边框的排版用表格不画网格线。
        static func tableHasBorder(_ table: Element, declarations: [String: String], sheet: EPUBStyleSheet?) -> (drawn: Bool, color: CGColor?) {
            if let value = try? table.attr("border"), !value.isEmpty, value != "0" { return (true, nil) }
            func parse(_ declarations: [String: String]) -> (Bool, CGColor?)? {
                for key in ["border", "border-top", "border-bottom", "border-left", "border-right", "border-width", "border-style"] {
                    guard let value = declarations[key]?.lowercased(), !value.isEmpty else { continue }
                    if value.contains("none") || value.hasPrefix("0 ") || value == "0" || value.contains("hidden") { continue }
                    let color = value.split(separator: " ").compactMap { Builder.color(String($0)) }.first
                    return (true, color)
                }
                return nil
            }
            if let found = parse(declarations) { return found }
            if let sheet, let cell = ((try? table.select("td, th").first()) ?? nil) {
                if let found = parse(sheet.declarations(for: cell)) { return found }
                if let inline = try? cell.attr("style"), !inline.isEmpty, let found = parse(EPUBStyleSheet.parseDeclarations(inline)) { return found }
            }
            return (false, nil)
        }

        static func naturalWidth(_ text: NSAttributedString) -> CGFloat {
            guard text.length > 0 else { return 0 }
            let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
            let size = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0), nil,
                                                                   CGSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude), nil)
            return ceil(size.width)
        }

        static func suggestedHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
            guard text.length > 0 else { return 0 }
            let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
            let size = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0), nil,
                                                                   CGSize(width: width, height: CGFloat.greatestFiniteMagnitude), nil)
            return ceil(size.height) + 1
        }

        private func placeImage(path imagePath: String, natural: CGSize, svgSource: String?, alt: String, style: Style,
                                declarations: [String: String], displayBlock: Bool) {
            let width = CGFloat(typesetting.pageWidth)
            let height = CGFloat(typesetting.pageHeight)
            let container = CGFloat(style.containerWidth > 0 ? min(style.containerWidth, typesetting.pageWidth) : typesetting.pageWidth)
            let fontSize = CGFloat(base * style.scale)

            if fullPageImage {
                endParagraph()
                if output.length > 0 { breaks.insert(output.length) }
                appendImage(EPUBImageRun(path: imagePath, size: CGSize(width: width, height: height), fullPage: true, alt: alt, svgSource: svgSource),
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
                appendImage(EPUBImageRun(path: imagePath, size: CGSize(width: w, height: h), fullPage: false, alt: alt, svgSource: svgSource),
                            ascent: h - descent, descent: descent, width: w, style: style, ownParagraph: false)
                return
            }
            // 块级图片：宽不超过版心、高不超过一页，等比缩放，不会被压扁。
            if typesetting.vertical {
                endParagraph()
                if output.length > 0 { breaks.insert(output.length) }
                appendImage(EPUBImageRun(path: imagePath, size: CGSize(width: width, height: height), fullPage: true, alt: alt, svgSource: svgSource),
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
            appendImage(EPUBImageRun(path: imagePath, size: CGSize(width: w, height: h), fullPage: false, alt: alt, svgSource: svgSource),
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

// MARK: - 替换净化 / 编辑正文（整章文字上改，保留格式，记下偏移变化）

/// 文字改动造成的偏移变化。每一轮（一条规则、一次编辑）的改动按位置排好，坐标是这一轮改动前的文字。
/// `forward`：原文偏移 → 显示偏移；`backward`：显示偏移 → 原文偏移。换了规则后阅读位置按原文偏移换算，停在同一个字。
public struct EPUBOffsetMap: Sendable, Equatable {
    public struct Edit: Sendable, Equatable {
        public var location: Int
        public var oldLength: Int
        public var newLength: Int

        public init(location: Int, oldLength: Int, newLength: Int) {
            self.location = location
            self.oldLength = oldLength
            self.newLength = newLength
        }
    }

    public private(set) var passes: [[Edit]]

    public init(passes: [[Edit]] = []) {
        self.passes = passes.filter { !$0.isEmpty }.map { $0.sorted { $0.location < $1.location } }
    }

    public var isIdentity: Bool { passes.isEmpty }

    public func forward(_ offset: Int) -> Int {
        var value = offset
        for pass in passes { value = Self.map(value, pass: pass, reverse: false) }
        return max(value, 0)
    }

    public func backward(_ offset: Int) -> Int {
        var value = offset
        for pass in passes.reversed() { value = Self.map(value, pass: pass, reverse: true) }
        return max(value, 0)
    }

    /// 一段文字的范围换算到原文：首尾落在被替换的文字里时扩到整处替换（替换前的整段原文）。
    public func backwardRange(_ range: NSRange) -> NSRange {
        var start = range.location
        var end = NSMaxRange(range)
        for pass in passes.reversed() {
            start = Self.mapBoundary(start, pass: pass, reverse: true, isEnd: false)
            end = max(Self.mapBoundary(end, pass: pass, reverse: true, isEnd: true), start)
        }
        return NSRange(location: max(start, 0), length: max(end - start, 0))
    }

    /// 原文的一段范围换算到显示文字（首尾落在被替换处时扩到整处替换后的文字）。
    public func forwardRange(_ range: NSRange) -> NSRange {
        var start = range.location
        var end = NSMaxRange(range)
        for pass in passes {
            start = Self.mapBoundary(start, pass: pass, reverse: false, isEnd: false)
            end = max(Self.mapBoundary(end, pass: pass, reverse: false, isEnd: true), start)
        }
        return NSRange(location: max(start, 0), length: max(end - start, 0))
    }

    /// 范围的起点 / 终点（不含）在一轮改动里的换算：落在某处改动的中间时，起点取这处改动的开头、终点取它的结尾。
    static func mapBoundary(_ offset: Int, pass: [Edit], reverse: Bool, isEnd: Bool) -> Int {
        var shift = 0
        for edit in pass {
            let fromStart = reverse ? edit.location + shift : edit.location
            let fromLength = reverse ? edit.newLength : edit.oldLength
            let toStart = reverse ? edit.location : edit.location + shift
            let toLength = reverse ? edit.oldLength : edit.newLength
            if isEnd {
                if offset <= fromStart { return offset + (toStart - fromStart) }
                if offset <= fromStart + fromLength { return toStart + toLength }
            } else {
                if offset < fromStart { return offset + (toStart - fromStart) }
                if offset < fromStart + fromLength || (fromLength == 0 && offset == fromStart) { return toStart }
            }
            shift += edit.newLength - edit.oldLength
        }
        return reverse ? offset - shift : offset + shift
    }

    /// 一轮改动里的换算。落在被替换的文字里的偏移：落到新文字里对应的字（不越过新文字的结尾）；
    /// 插入点上的偏移跟着原来的字往后移。
    static func map(_ offset: Int, pass: [Edit], reverse: Bool) -> Int {
        var shift = 0 // 前面各处改动累计的长度变化（新 - 旧）
        for edit in pass {
            let oldStart = edit.location
            let newStart = edit.location + shift
            if reverse {
                if offset < newStart { return offset - shift }
                if offset < newStart + edit.newLength {
                    return oldStart + min(offset - newStart, max(edit.oldLength - 1, 0))
                }
            } else {
                if offset < oldStart { return offset + shift }
                if offset < oldStart + edit.oldLength {
                    return newStart + min(offset - oldStart, max(edit.newLength - 1, 0))
                }
            }
            shift += edit.newLength - edit.oldLength
        }
        return reverse ? offset - shift : offset + shift
    }
}

/// 「编辑正文」的一处改动：在原文 `location` 处，把 `original` 换成 `replacement`；
/// `context` 是前面几个字，原文因为规则变了位置时用它重新找到这一处。
public struct EPUBTextEdit: Codable, Sendable, Hashable {
    public var location: Int
    public var context: String
    public var original: String
    public var replacement: String
    /// 1：位置和原文字按「替换净化之前」的文字记（新版本），先于替换净化套用；
    /// nil：旧版本按显示的文字记，在替换净化之后套用。
    public var anchor: Int?

    public init(location: Int, context: String, original: String, replacement: String, anchor: Int? = nil) {
        self.location = location
        self.context = context
        self.original = original
        self.replacement = replacement
        self.anchor = anchor
    }

    public var anchoredToSource: Bool { anchor == 1 }
}

/// 编辑前后两份文字的差异（按行对齐，再在不同的行里去掉相同的头尾），以及把差异套回带格式的文字。
public enum EPUBTextDiff {
    public static func edits(from old: String, to new: String) -> [EPUBTextEdit] {
        guard old != new else { return [] }
        let oldLines = lines(old)
        let newLines = lines(new)
        let n = oldLines.count, m = newLines.count
        var hunks: [(oldStart: Int, oldEnd: Int, newStart: Int, newEnd: Int)] = []
        if n * m <= 4_000_000 {
            // 最长公共子序列（按行）。
            var table = [[Int32]](repeating: [Int32](repeating: 0, count: m + 1), count: n + 1)
            if n > 0 && m > 0 {
                for i in stride(from: n - 1, through: 0, by: -1) {
                    for j in stride(from: m - 1, through: 0, by: -1) {
                        table[i][j] = oldLines[i] == newLines[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
                    }
                }
            }
            var i = 0, j = 0
            var hunkStart: (Int, Int)?
            while i < n || j < m {
                if i < n, j < m, oldLines[i] == newLines[j] {
                    if let start = hunkStart { hunks.append((start.0, i, start.1, j)); hunkStart = nil }
                    i += 1; j += 1
                } else {
                    if hunkStart == nil { hunkStart = (i, j) }
                    if j < m, i == n || table[i][j + 1] >= table[i + 1][j] { j += 1 } else { i += 1 }
                }
            }
            if let start = hunkStart { hunks.append((start.0, n, start.1, m)) }
        } else {
            hunks = [(0, n, 0, m)]
        }
        // 行号 → UTF-16 偏移
        var oldOffsets = [0], newOffsets = [0]
        for line in oldLines { oldOffsets.append(oldOffsets.last! + (line as NSString).length) }
        for line in newLines { newOffsets.append(newOffsets.last! + (line as NSString).length) }
        let oldText = old as NSString, newText = new as NSString
        var result: [EPUBTextEdit] = []
        for hunk in hunks {
            var oldRange = NSRange(location: oldOffsets[hunk.oldStart], length: oldOffsets[hunk.oldEnd] - oldOffsets[hunk.oldStart])
            var newRange = NSRange(location: newOffsets[hunk.newStart], length: newOffsets[hunk.newEnd] - newOffsets[hunk.newStart])
            // 去掉相同的开头、结尾，改动只留下真正不同的字。
            while oldRange.length > 0, newRange.length > 0, oldText.character(at: oldRange.location) == newText.character(at: newRange.location) {
                oldRange.location += 1; oldRange.length -= 1; newRange.location += 1; newRange.length -= 1
            }
            while oldRange.length > 0, newRange.length > 0,
                  oldText.character(at: NSMaxRange(oldRange) - 1) == newText.character(at: NSMaxRange(newRange) - 1) {
                oldRange.length -= 1; newRange.length -= 1
            }
            guard oldRange.length > 0 || newRange.length > 0 else { continue }
            // 不把一个字（代理对）拆开：两边同样扩展。
            let expanded = oldRange.length > 0 ? oldText.rangeOfComposedCharacterSequences(for: oldRange) : oldRange
            let extraStart = oldRange.location - expanded.location
            let extraEnd = NSMaxRange(expanded) - NSMaxRange(oldRange)
            if extraStart > 0 || extraEnd > 0, newRange.location >= extraStart, NSMaxRange(newRange) + extraEnd <= newText.length {
                oldRange = expanded
                newRange = NSRange(location: newRange.location - extraStart, length: newRange.length + extraStart + extraEnd)
            }
            let contextStart = max(oldRange.location - 12, 0)
            let context = oldText.substring(with: NSRange(location: contextStart, length: oldRange.location - contextStart))
            result.append(EPUBTextEdit(location: oldRange.location, context: context,
                                       original: oldText.substring(with: oldRange),
                                       replacement: newText.substring(with: newRange)))
        }
        return result
    }

    /// 编辑正文的改动换算到基准文字（替换净化之前）：先比出显示文字的改动，再把每处的范围按偏移变化换回基准文字，
    /// 落在被替换的文字里时扩到整处替换（连同替换前的原文一起换掉），重叠的几处合成一处；
    /// 换上的文字取编辑后文字里对应的那一段。这样记下的改动不依赖净化规则，规则改了也能找到。
    public static func anchoredEdits(displayed: String, edited: String, base: String, map: EPUBOffsetMap) -> [EPUBTextEdit] {
        let raw = edits(from: displayed, to: edited)
        guard !raw.isEmpty else { return [] }
        let shown = displayed as NSString
        let source = base as NSString
        let target = edited as NSString
        struct Group { var source: NSRange; var shown: NSRange; var deltaBefore: Int; var delta: Int }
        var groups: [Group] = []
        var deltaBefore = 0
        for edit in raw {
            let length = (edit.original as NSString).length
            let delta = (edit.replacement as NSString).length - length
            let range = NSRange(location: edit.location, length: length)
            var sourceRange = map.isIdentity ? range : map.backwardRange(range)
            if var last = groups.last, sourceRange.location <= NSMaxRange(last.source) {
                // 和前一处落在同一处替换里：合成一处。
                let end = max(NSMaxRange(last.source), NSMaxRange(sourceRange))
                last.source = NSRange(location: last.source.location, length: end - last.source.location)
                last.shown = map.isIdentity ? last.source : map.forwardRange(last.source)
                last.delta += delta
                groups[groups.count - 1] = last
            } else {
                sourceRange = NSRange(location: min(sourceRange.location, source.length),
                                      length: min(sourceRange.length, max(source.length - sourceRange.location, 0)))
                let shownRange = map.isIdentity ? sourceRange : map.forwardRange(sourceRange)
                groups.append(Group(source: sourceRange, shown: shownRange, deltaBefore: deltaBefore, delta: delta))
            }
            deltaBefore += delta
        }
        var result: [EPUBTextEdit] = []
        for group in groups {
            let start = group.shown.location + group.deltaBefore
            let end = NSMaxRange(group.shown) + group.deltaBefore + group.delta
            guard start >= 0, end >= start, end <= target.length, NSMaxRange(group.shown) <= shown.length,
                  NSMaxRange(group.source) <= source.length else { continue }
            let replacement = target.substring(with: NSRange(location: start, length: end - start))
            let original = source.substring(with: group.source)
            guard original != replacement else { continue }
            let contextStart = max(group.source.location - 12, 0)
            let context = source.substring(with: NSRange(location: contextStart, length: group.source.location - contextStart))
            result.append(EPUBTextEdit(location: group.source.location, context: context, original: original,
                                       replacement: replacement, anchor: 1))
        }
        return result
    }

    /// 按换行切开，每行保留自己的换行符。
    static func lines(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if character == "\n" || character == "\u{2028}" {
                result.append(current)
                current = ""
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// 把一组改动（同一次保存，坐标都是保存前的文字）套到带格式的文字上；返回这一轮的偏移变化。
    /// 原文位置变了时用前文和原文字重新找，找不到的改动跳过。
    @discardableResult
    public static func apply(_ edits: [EPUBTextEdit], to string: NSMutableAttributedString) -> [EPUBOffsetMap.Edit] {
        applyCounting(edits, to: string).pass
    }

    /// 同 `apply`，另外返回找不到位置（跳过）的改动数。
    public static func applyCounting(_ edits: [EPUBTextEdit], to string: NSMutableAttributedString)
        -> (pass: [EPUBOffsetMap.Edit], missed: Int, ranges: [NSRange]) {
        let text = string.string as NSString
        var located: [(range: NSRange, replacement: String)] = []
        var missed = 0
        for edit in edits {
            guard let range = locate(edit, in: text) else { missed += 1; continue }
            if located.contains(where: { NSIntersectionRange($0.range, range).length > 0 || ($0.range.location == range.location && range.length == 0) }) { continue }
            located.append((range, edit.replacement))
        }
        located.sort { $0.range.location > $1.range.location }
        var pass: [EPUBOffsetMap.Edit] = []
        for item in located {
            EPUBContentReplacer.replace(in: string, range: item.range, with: item.replacement)
            pass.append(EPUBOffsetMap.Edit(location: item.range.location, oldLength: item.range.length,
                                           newLength: (item.replacement as NSString).length))
        }
        // 改过的文字在改完之后的位置（按位置从前往后累计长度变化）。
        var ranges: [NSRange] = []
        var shift = 0
        for item in located.reversed() {
            let length = (item.replacement as NSString).length
            ranges.append(NSRange(location: item.range.location + shift, length: length))
            shift += length - item.range.length
        }
        return (pass.reversed(), missed, ranges)
    }

    static func locate(_ edit: EPUBTextEdit, in text: NSString) -> NSRange? {
        let length = (edit.original as NSString).length
        let contextLength = (edit.context as NSString).length
        func matches(at location: Int) -> Bool {
            guard location >= 0, location + length <= text.length else { return false }
            if length > 0, text.substring(with: NSRange(location: location, length: length)) != edit.original { return false }
            if contextLength > 0 {
                guard location >= contextLength,
                      text.substring(with: NSRange(location: location - contextLength, length: contextLength)) == edit.context else { return false }
            }
            return true
        }
        if matches(at: edit.location) { return NSRange(location: edit.location, length: length) }
        // 位置变了（换了净化规则）：在整章里找「前文 + 原文字」，取离原位置最近的一处。
        let needle = edit.context + edit.original
        guard !needle.isEmpty else { return nil }
        var best: Int?
        var search = NSRange(location: 0, length: text.length)
        while search.length > 0 {
            let found = text.range(of: needle, options: [.literal], range: search)
            guard found.location != NSNotFound else { break }
            let location = found.location + contextLength
            if best == nil || abs(location - edit.location) < abs(best! - edit.location) { best = location }
            search = NSRange(location: found.location + 1, length: text.length - found.location - 1)
        }
        return best.map { NSRange(location: $0, length: length) }
    }
}

/// 替换净化规则（作用于正文的规则）用在 EPUB 引擎上：整章转成文字后在纯文字上匹配，
/// 所以规则能跨越 <b>、<span> 这些格式标签；替换进去的文字沿用被替换处的格式；图片、表格占位字符不会被替换掉。
/// `@js:` 规则用脚本引擎逐处计算替换内容（和文字阅读页同一个 JavaScriptRuleEvaluator）。
public final class EPUBContentReplacer: @unchecked Sendable {
    public struct Rule: Sendable {
        public var name: String
        public var pattern: String
        public var replacement: String
        public var isRegex: Bool
        public var timeoutMilliseconds: Int64

        public init(name: String, pattern: String, replacement: String, isRegex: Bool, timeoutMilliseconds: Int64) {
            self.name = name
            self.pattern = pattern
            self.replacement = replacement
            self.isRegex = isRegex
            self.timeoutMilliseconds = timeoutMilliseconds
        }

        var script: String? {
            isRegex && replacement.hasPrefix("@js:") ? String(replacement.dropFirst(4)) : nil
        }
    }

    public let rules: [Rule]
    public let book: Book?
    private let expressions: [NSRegularExpression?]

    public init(rules: [Rule], book: Book?) {
        self.rules = rules
        self.book = book
        expressions = rules.map { rule -> NSRegularExpression? in
            guard rule.isRegex else { return nil }
            return try? NSRegularExpression(pattern: rule.pattern)
        }
    }

    /// 纯文字（标题、注释、页眉）：不跑脚本规则。
    public func applyPlain(_ text: String) -> String {
        var value = text
        for (index, rule) in rules.enumerated() where rule.script == nil {
            if rule.isRegex {
                guard let expression = expressions[index] else { continue }
                let range = NSRange(location: 0, length: (value as NSString).length)
                guard expression.firstMatch(in: value, range: range) != nil else { continue }
                value = expression.stringByReplacingMatches(in: value, range: range, withTemplate: rule.replacement)
            } else if value.contains(rule.pattern) {
                value = value.replacingOccurrences(of: rule.pattern, with: rule.replacement)
            }
        }
        return value
    }

    /// 整章：每条规则一轮，返回各轮的偏移变化。
    /// `protected`：不能被规则改动的范围（编辑正文改过的文字）；匹配和它们重叠时跳过。
    public func apply(to string: NSMutableAttributedString, title: String, path: String, spineIndex: Int,
                      protected initialProtected: [NSRange] = []) -> [[EPUBOffsetMap.Edit]] {
        var passes: [[EPUBOffsetMap.Edit]] = []
        var protected = initialProtected
        func isProtected(_ range: NSRange) -> Bool {
            protected.contains { guarded in
                if guarded.length == 0 { return range.location < guarded.location && guarded.location < NSMaxRange(range) }
                return range.location < NSMaxRange(guarded) && guarded.location < NSMaxRange(range)
                    || (range.length == 0 && range.location > guarded.location && range.location < NSMaxRange(guarded))
            }
        }
        var evaluatorChapter: BookChapter?
        for (index, rule) in rules.enumerated() {
            guard string.length > 0, !rule.pattern.isEmpty else { continue }
            let text = string.string
            let ns = text as NSString
            var replacements: [(range: NSRange, text: String)] = []
            if rule.isRegex {
                guard let expression = expressions[index] else { continue }
                let milliseconds = rule.timeoutMilliseconds <= 0 ? 3_000 : min(rule.timeoutMilliseconds, 60_000)
                let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(milliseconds) * 1_000_000
                var matches: [NSTextCheckingResult] = []
                var timedOut = false
                expression.enumerateMatches(in: text, options: .reportProgress, range: NSRange(location: 0, length: ns.length)) { match, _, stop in
                    if DispatchTime.now().uptimeNanoseconds >= deadline { timedOut = true; stop.pointee = true; return }
                    if let match, matches.count < 20_000 { matches.append(match) }
                }
                guard !timedOut, !matches.isEmpty else { continue }
                if let script = rule.script {
                    // @js: 规则：脚本的返回值当作替换模板（和文字阅读页一样展开 $1，转义反斜杠）。
                    if evaluatorChapter == nil {
                        evaluatorChapter = BookChapter(url: path, title: title, bookUrl: book?.bookUrl ?? "", index: spineIndex)
                    }
                    let evaluate = JavaScriptRuleEvaluator().replacementEvaluator(
                        script: script, book: book ?? Book(bookUrl: "", name: ""), chapter: evaluatorChapter!)
                    for match in matches {
                        guard DispatchTime.now().uptimeNanoseconds < deadline + 2_000_000_000 else { break }
                        guard let value = try? evaluate(ns.substring(with: match.range)) else { continue }
                        let template = value.replacingOccurrences(of: "\\", with: "\\\\")
                        replacements.append((match.range, expression.replacementString(for: match, in: text, offset: 0, template: template)))
                    }
                } else {
                    for match in matches {
                        replacements.append((match.range, expression.replacementString(for: match, in: text, offset: 0, template: rule.replacement)))
                    }
                }
            } else {
                var search = NSRange(location: 0, length: ns.length)
                while search.length > 0 {
                    let found = ns.range(of: rule.pattern, options: [.literal], range: search)
                    guard found.location != NSNotFound, found.length > 0 else { break }
                    replacements.append((found, rule.replacement))
                    let next = NSMaxRange(found)
                    search = NSRange(location: next, length: ns.length - next)
                }
            }
            var pass: [EPUBOffsetMap.Edit] = []
            for item in replacements.reversed() {
                guard item.range.length > 0 || !item.text.isEmpty else { continue }
                if ns.substring(with: item.range) == item.text { continue }
                // 图片、表格占位字符不替换（替换掉图片就没了）。
                if ns.range(of: "\u{FFFC}", options: [.literal], range: item.range).location != NSNotFound { continue }
                if !protected.isEmpty, isProtected(item.range) { continue }
                Self.replace(in: string, range: item.range, with: item.text)
                pass.append(EPUBOffsetMap.Edit(location: item.range.location, oldLength: item.range.length,
                                               newLength: (item.text as NSString).length))
            }
            if !pass.isEmpty {
                let ordered = Array(pass.reversed())
                passes.append(ordered)
                if !protected.isEmpty {
                    let map = EPUBOffsetMap(passes: [ordered])
                    protected = protected.map { map.forwardRange($0) }
                }
            }
        }
        return passes
    }

    /// 替换一段文字：新文字沿用被替换处第一个字的格式（插入时沿用前一个字），不带图片 / 表格属性。
    static func replace(in string: NSMutableAttributedString, range: NSRange, with replacement: String) {
        guard NSMaxRange(range) <= string.length else { return }
        var attributes: [NSAttributedString.Key: Any] = [:]
        if string.length > 0 {
            let index = range.length > 0 ? range.location : max(range.location - 1, 0)
            attributes = string.attributes(at: min(index, string.length - 1), effectiveRange: nil)
        }
        for key in [EPUBAttribute.image, EPUBAttribute.tableRow, EPUBAttribute.runDelegate, EPUBAttribute.ruby] {
            attributes[key] = nil
        }
        string.replaceCharacters(in: range, with: NSAttributedString(string: replacement, attributes: attributes))
    }
}

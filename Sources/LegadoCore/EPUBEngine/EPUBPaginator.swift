import CoreGraphics
import CoreText
import Foundation

/// 排好的一行（横排）：CTLine + 行首位置。baseline 从正文区顶部往下量（UIKit 方向）。
public struct EPUBLaidLine: @unchecked Sendable {
    public let line: CTLine
    public let range: NSRange
    public let x: CGFloat
    public let baseline: CGFloat
    public let ascent: CGFloat
    public let descent: CGFloat
    public let width: CGFloat
}

/// 一页：正文的字符范围 + 排好的行（横排）或 CTFrame（竖排）；整页图片页两者都没有。
public final class EPUBPage: @unchecked Sendable {
    public let index: Int
    public let range: NSRange
    /// 竖排用 CTFramesetter 排的 CTFrame。
    public let frame: CTFrame?
    /// 横排用自研逐行排版（中文禁则、标点挤压、行高可控）排好的行。
    public let lines: [EPUBLaidLine]
    public let fullPageImage: EPUBImageRun?
    /// 本页文字实际占用的高度（上下滚动模式按它排列，章末短页不留大片空白）。
    public let usedHeight: CGFloat

    init(index: Int, range: NSRange, frame: CTFrame?, lines: [EPUBLaidLine] = [], fullPageImage: EPUBImageRun?, usedHeight: CGFloat) {
        self.index = index
        self.range = range
        self.frame = frame
        self.lines = lines
        self.fullPageImage = fullPageImage
        self.usedHeight = usedHeight
    }

    func with(index: Int, range: NSRange) -> EPUBPage {
        EPUBPage(index: index, range: range, frame: frame, lines: lines, fullPageImage: fullPageImage, usedHeight: usedHeight)
    }
}

/// 一个 spine 文件按当前排版设置分好的页。
public final class EPUBChapterLayout: @unchecked Sendable {
    public let content: EPUBChapterContent
    public let typesetting: EPUBTypesetting
    public let pages: [EPUBPage]

    init(content: EPUBChapterContent, typesetting: EPUBTypesetting, pages: [EPUBPage]) {
        self.content = content
        self.typesetting = typesetting
        self.pages = pages
    }

    public var spineIndex: Int { content.spineIndex }

    /// 包含这个字符偏移的页（偏移落在两页之间的空白里时取后一页）。
    public func pageIndex(forOffset offset: Int) -> Int {
        guard !pages.isEmpty else { return 0 }
        var low = 0
        var high = pages.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if pages[mid].range.location <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// 本页开头在本章里的比例（0～1）。
    public func fraction(ofPage index: Int) -> Double {
        guard pages.indices.contains(index), content.length > 0 else { return 0 }
        return min(Double(pages[index].range.location) / Double(content.length), 1)
    }

    public func offset(forFraction fraction: Double) -> Int {
        Int((Double(content.length) * min(max(fraction, 0), 1)).rounded(.down))
    }
}

/// 自研 EPUB 引擎（第 3 层）：分页。
/// 横排：CTTypesetter 逐行断行，断点按中文禁则调整（行首不放「，。」」，行尾不放「「（」，「……」「——」不拆开），
///       非段末行两端对齐；行距、段距由排版设置决定；标题不单独留在页底。
/// 竖排：CTFramesetter（从右往左逐列）。
/// 强制分页点（整页图片、page-break-before）把章节分成几段，每段单独分页。
public enum EPUBPaginator {
    public static func layout(content: EPUBChapterContent, typesetting: EPUBTypesetting) -> EPUBChapterLayout {
        let string = content.attributedString
        let length = string.length
        let size = CGSize(width: max(typesetting.pageWidth, 40), height: max(typesetting.pageHeight, 40))
        guard length > 0 else {
            return EPUBChapterLayout(content: content, typesetting: typesetting,
                                     pages: [EPUBPage(index: 0, range: NSRange(location: 0, length: 0), frame: nil, fullPageImage: nil, usedHeight: 0)])
        }
        let text = string.string as NSString
        var cuts = content.breaks.filter { $0 > 0 && $0 < length }
        cuts.append(length)
        var pages: [EPUBPage] = []
        var segmentStart = 0
        let typesetter = typesetting.vertical ? nil : CTTypesetterCreateWithAttributedString(string as CFAttributedString)
        let framesetter = typesetting.vertical ? CTFramesetterCreateWithAttributedString(string as CFAttributedString) : nil
        /// 竖排里单独成页的表格：按横排逐行排（网格）。
        var tableTypesetter: CTTypesetter?
        for segmentEnd in Array(Set(cuts)).sorted() where segmentEnd > segmentStart {
            let segment = NSRange(location: segmentStart, length: segmentEnd - segmentStart)
            if let image = fullPageImage(in: string, range: segment) {
                pages.append(EPUBPage(index: pages.count, range: segment, frame: nil, fullPageImage: image, usedHeight: size.height))
            } else if typesetting.vertical, isTableOnly(string, text: text, range: segment) {
                if tableTypesetter == nil { tableTypesetter = CTTypesetterCreateWithAttributedString(string as CFAttributedString) }
                if let tableTypesetter {
                    pages += layoutLines(string: string, text: text, typesetter: tableTypesetter, segment: segment, size: size,
                                         publisherStyles: typesetting.publisherStyles)
                }
            } else if let typesetter {
                pages += layoutLines(string: string, text: text, typesetter: typesetter, segment: segment, size: size,
                                     publisherStyles: typesetting.publisherStyles)
            } else if let framesetter {
                pages += layoutFrames(text: text, framesetter: framesetter, segment: segment, size: size, isLastSegment: segmentEnd == length && pages.isEmpty)
            }
            segmentStart = segmentEnd
        }
        if pages.isEmpty {
            pages.append(EPUBPage(index: 0, range: NSRange(location: 0, length: length), frame: nil, fullPageImage: nil, usedHeight: 0))
        }
        // 每个偏移都要有所属页：首页从 0 开始，末页到结尾，相邻页首尾衔接（被跳过的空白并入前一页）。
        var normalized: [EPUBPage] = []
        for (index, page) in pages.enumerated() {
            let start = index == 0 ? 0 : page.range.location
            let end = index == pages.count - 1 ? length : pages[index + 1].range.location
            normalized.append(page.with(index: index, range: NSRange(location: start, length: max(end - start, 0))))
        }
        return EPUBChapterLayout(content: content, typesetting: typesetting, pages: normalized)
    }

    // MARK: - 横排逐行

    struct ParagraphMetrics {
        var alignment: CTTextAlignment = .natural
        var firstIndent: CGFloat = 0
        var headIndent: CGFloat = 0
        var tailIndent: CGFloat = 0
        var lineSpacing: CGFloat = 0
        var spacingBefore: CGFloat = 0
        var spacingAfter: CGFloat = 0

        init(_ style: CTParagraphStyle?) {
            guard let style else { return }
            func float(_ spec: CTParagraphStyleSpecifier) -> CGFloat {
                var value: CGFloat = 0
                _ = CTParagraphStyleGetValueForSpecifier(style, spec, MemoryLayout<CGFloat>.size, &value)
                return value
            }
            var align = CTTextAlignment.natural
            _ = CTParagraphStyleGetValueForSpecifier(style, .alignment, MemoryLayout<CTTextAlignment>.size, &align)
            alignment = align
            firstIndent = float(.firstLineHeadIndent)
            headIndent = float(.headIndent)
            tailIndent = abs(float(.tailIndent))
            lineSpacing = float(.minimumLineSpacing)
            spacingBefore = float(.paragraphSpacingBefore)
            spacingAfter = float(.paragraphSpacing)
        }
    }

    /// 一行的断点：先让 CoreText 按宽度建议（已遵守 Unicode 断行规则），再按中文禁则往前挪。
    static func lineBreak(typesetter: CTTypesetter, text: NSString, start: Int, end: Int, width: CGFloat) -> Int {
        var count = CTTypesetterSuggestLineBreak(typesetter, start, Double(max(width, 1)))
        if count <= 0 { count = 1 }
        var breakAt = min(start + count, end)
        guard breakAt < end else { return breakAt }
        // 断点后面只剩段尾换行：整段放得下。
        if breakAt == end - 1, text.character(at: breakAt) == 0x0A { return end }
        var adjusted = breakAt
        var steps = 0
        while adjusted - start > 1, steps < 4, EPUBCJKRules.breakViolates(text, at: adjusted) {
            adjusted -= 1
            steps += 1
        }
        if adjusted - start >= 1, !EPUBCJKRules.breakViolates(text, at: adjusted) { breakAt = adjusted }
        // 不把一个字（代理对、组合字符）拆开。
        let composed = text.rangeOfComposedCharacterSequence(at: breakAt)
        if composed.location < breakAt, composed.location > start { breakAt = composed.location }
        return breakAt
    }

    /// 行首是一段带左右内边距的行内色块的开头、而且它前面没有可以加字距的字（段首）时，这一行要补上的左内边距。
    static func unreservedLeadingPad(_ string: NSAttributedString, text: NSString, at location: Int, length: Int) -> CGFloat {
        guard length > 0, location >= 0, location < string.length,
              let box = string.attribute(EPUBAttribute.inlineBox, at: location, effectiveRange: nil) as? EPUBInlineBox,
              box.paddingX > 0.3 else { return 0 }
        // 前一个字在同一段（同一行或上一行）：排版时已经在它后面留了左内边距（reserveInlinePadding）。
        if location > 0, text.character(at: location - 1) != 0x0A { return 0 }
        return box.paddingX
    }

    static func layoutLines(string: NSAttributedString, text: NSString, typesetter: CTTypesetter,
                            segment: NSRange, size: CGSize, publisherStyles: Bool = true) -> [EPUBPage] {
        var pages: [EPUBPage] = []
        var lines: [EPUBLaidLine] = []
        var pageStart = segment.location
        var y: CGFloat = 0            // 本页已用高度
        var pendingSpacing: CGFloat = 0
        let segmentEnd = NSMaxRange(segment)

        /// 本段（segment）的第一页：书里给开头元素的上边距（div.foot { margin-top: 20% }、h1 { margin-top: 30% }）照样留出来，
        /// 和原版排版一样；之后的页从页顶开始，只给在本页开头的块留出上边框和上内边距的位置。
        var firstPageOfSegment = true

        func flush(endingAt end: Int) {
            guard !lines.isEmpty || end > pageStart else { return }
            firstPageOfSegment = false
            let range = NSRange(location: pageStart, length: max(end - pageStart, 0))
            let used = lines.last.map { $0.baseline + $0.descent } ?? 0
            if !lines.isEmpty || !isBlank(text, range: range) {
                pages.append(EPUBPage(index: pages.count, range: range, frame: nil, lines: lines, fullPageImage: nil, usedHeight: min(used, size.height)))
            }
            lines = []
            pageStart = end
            y = 0
        }

        var paragraphStart = segment.location
        /// 从段落中间续排（孤行 / 寡行控制把上一页的末行挪下来时）：第一行不再用首行缩进，也不加段前距。
        var continuesParagraph = false
        paragraphLoop: while paragraphStart < segmentEnd {
            // 段落范围（含段尾换行）
            var paragraphEnd = paragraphStart
            while paragraphEnd < segmentEnd, text.character(at: paragraphEnd) != 0x0A { paragraphEnd += 1 }
            if paragraphEnd < segmentEnd { paragraphEnd += 1 }
            let style = string.attribute(EPUBAttribute.paragraph, at: paragraphStart, effectiveRange: nil)
            let metrics = ParagraphMetrics(style.map { $0 as! CTParagraphStyle })
            if !continuesParagraph { pendingSpacing += metrics.spacingBefore }

            var lineStart = paragraphStart
            let iterationIsContinuation = continuesParagraph
            var firstLine = !continuesParagraph
            continuesParagraph = false
            var paragraphLines: [(range: NSRange, line: CTLine, x: CGFloat, ascent: CGFloat, descent: CGFloat, width: CGFloat)] = []
            while lineStart < paragraphEnd {
                let indent = firstLine ? metrics.firstIndent : metrics.headIndent
                let available = max(size.width - indent - metrics.tailIndent, 12)
                let breakAt = lineBreak(typesetter: typesetter, text: text, start: lineStart, end: paragraphEnd, width: available)
                let isLast = breakAt >= paragraphEnd
                var range = NSRange(location: lineStart, length: breakAt - lineStart)
                // 行尾的换行符不参与排版宽度
                if range.length > 0, text.character(at: NSMaxRange(range) - 1) == 0x0A { range.length -= 1 }
                // 注意 CFRange 长度 0 表示「到结尾」：只有换行符的行用换行符本身建行。
                var line = CTTypesetterCreateLine(typesetter, CFRange(location: range.location, length: max(range.length, 1)))
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                var width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
                let trailing = CGFloat(CTLineGetTrailingWhitespaceWidth(line))
                // 行首就是带内边距的行内色块（单独一行的「第一章」序号）：左内边距没法加在前一个字上（前面是换行），
                // 排版宽度里只有右内边距，居中时整块偏左半个内边距、色块左边还会伸出去。这里把左内边距补进这一行。
                let leadPad = Self.unreservedLeadingPad(string, text: text, at: range.location, length: range.length)
                var x = indent + leadPad
                switch metrics.alignment {
                case .center:
                    x += max((available - (width - trailing) - leadPad) / 2, 0)
                case .right:
                    x += max(available - (width - trailing) - leadPad, 0)
                case .justified, .natural, .left:
                    // 两端对齐：段末行、以强制换行结束的行不拉伸；内容太短（不到 6 成）也不拉伸，避免字距稀疏。
                    let endsWithBreak = range.length > 0 && text.character(at: NSMaxRange(range) - 1) == 0x2028
                    if metrics.alignment == .justified, !isLast, !endsWithBreak, width - trailing > available * 0.6,
                       let justified = CTLineCreateJustifiedLine(line, 1.0, Double(available)) {
                        line = justified
                        width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
                    }
                default:
                    break
                }
                if ascent + descent <= 0 { ascent = 1 }
                paragraphLines.append((NSRange(location: lineStart, length: breakAt - lineStart), line, x, ascent, descent + max(leading, 0), width))
                lineStart = breakAt
                firstLine = false
            }

            // 表格里跨行合并的几行：整组放不下本页（而一页放得下）时整组挪到下一页。
            let keepHeight = (string.attribute(EPUBAttribute.tableRow, at: paragraphStart, effectiveRange: nil) as? EPUBTableRow)?.groupHeight ?? 0
            for (index, item) in paragraphLines.enumerated() {
                let needed = index == 0 && keepHeight <= size.height ? max(item.ascent + item.descent, keepHeight) : item.ascent + item.descent
                // 页首留白（章首上边距、框的上边框）不能把这一行 / 这组表格行挤出页面。
                // 章首上边距只在「使用书籍样式」时保留（关掉书籍样式时和以前一样从页顶开始，分页不变）。
                let rawLeading = firstPageOfSegment && publisherStyles ? min(pendingSpacing, size.height * 0.3) : boxTopRoom(string, at: paragraphStart)
                let leading = min(rawLeading, max(size.height - needed, 0))
                let spacingAbove = index == 0 ? (lines.isEmpty ? leading : pendingSpacing) : metrics.lineSpacing
                var top = y + spacingAbove
                if top + needed > size.height + 0.5, !lines.isEmpty {
                    var carryFrom = item.range.location
                    var carriesMidParagraph = index > 0
                    if index == 0, let previousHeadingStart = trailingHeadingStart(lines: lines, string: string) {
                        // 标题不单独留在页底：标题是本页最后几行时整个标题挪到下一页。
                        carryFrom = previousHeadingStart
                        carriesMidParagraph = false
                    } else if index == 1, paragraphLines.count > 1, isHeading(string, at: paragraphStart) == false,
                              let first = lines.first, first.range.location < paragraphLines[0].range.location {
                        // 孤行：段落只有第一行留在页底 → 整段从下一页开始（参考 Yuedu-reader 的孤行 / 寡行控制）。
                        carryFrom = paragraphLines[0].range.location
                        carriesMidParagraph = iterationIsContinuation
                    } else if index >= 2, index == paragraphLines.count - 1, isHeading(string, at: paragraphStart) == false {
                        // 寡行：段落最后一行单独到了下一页 → 再带一行下去，下一页至少两行；
                        // 带走后本页只剩这段的第一行（三行的段落）时整段挪下去，免得又在页底留下孤行。
                        let carryLine = index == 2 && !iterationIsContinuation ? 0 : index - 1
                        if let first = lines.first, first.range.location < paragraphLines[carryLine].range.location {
                            carryFrom = paragraphLines[carryLine].range.location
                            carriesMidParagraph = carryLine > 0 || iterationIsContinuation
                        }
                    }
                    if carryFrom < item.range.location {
                        lines.removeAll { $0.range.location >= carryFrom }
                    }
                    flush(endingAt: carryFrom)
                    if carryFrom < item.range.location {
                        // 回到挪下来的那一行重新排（迭代而不是递归，长章节也不会加深调用栈）。
                        paragraphStart = carryFrom
                        continuesParagraph = carriesMidParagraph
                        pendingSpacing = 0
                        continue paragraphLoop
                    }
                    top = index == 0 ? min(boxTopRoom(string, at: paragraphStart), max(size.height - needed, 0)) : 0
                }
                let baseline = top + item.ascent
                lines.append(EPUBLaidLine(line: item.line, range: item.range, x: item.x, baseline: baseline,
                                          ascent: item.ascent, descent: item.descent, width: item.width))
                y = baseline + item.descent
            }
            pendingSpacing = metrics.spacingAfter
            paragraphStart = paragraphEnd
        }
        flush(endingAt: segmentEnd)
        return pages
    }

    /// 从这一段开始的块（EPUBBlockBox）在页顶要留的高度：上内边距 + 上边框。
    static func boxTopRoom(_ string: NSAttributedString, at location: Int) -> CGFloat {
        guard location < string.length, let boxes = string.attribute(EPUBAttribute.blocks, at: location, effectiveRange: nil) as? [EPUBBlockBox] else { return 0 }
        return min(boxes.filter { $0.range.location == location && $0.drawsSomething }
            .reduce(0) { $0 + $1.paddingTop + ($1.top?.width ?? 0) }, 120)
    }

    private static func isHeading(_ string: NSAttributedString, at location: Int) -> Bool {
        guard location < string.length else { return false }
        return string.attribute(EPUBAttribute.heading, at: location, effectiveRange: nil) != nil
    }

    /// 本页末尾连续的标题行从哪个偏移开始（本页只有标题时不挪，避免死循环）。
    private static func trailingHeadingStart(lines: [EPUBLaidLine], string: NSAttributedString) -> Int? {
        var start: Int?
        for line in lines.reversed() {
            guard line.range.length > 0,
                  string.attribute(EPUBAttribute.heading, at: line.range.location, effectiveRange: nil) != nil else { break }
            start = line.range.location
        }
        guard let start, let first = lines.first, first.range.location < start else { return nil }
        return start
    }

    // MARK: - 竖排（CTFramesetter）

    static func layoutFrames(text: NSString, framesetter: CTFramesetter, segment: NSRange, size: CGSize, isLastSegment: Bool) -> [EPUBPage] {
        let path = CGPath(rect: CGRect(origin: .zero, size: size), transform: nil)
        let frameAttributes = [kCTFrameProgressionAttributeName: NSNumber(value: CTFrameProgression.rightToLeft.rawValue)] as CFDictionary
        var pages: [EPUBPage] = []
        var location = segment.location
        let end = NSMaxRange(segment)
        var guardCount = 0
        while location < end && guardCount < 100_000 {
            guardCount += 1
            var frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: end - location), path, frameAttributes)
            var visible = CTFrameGetVisibleStringRange(frame)
            if visible.length <= 0 {
                let tall = CGPath(rect: CGRect(x: 0, y: 0, width: size.width * 4, height: size.height), transform: nil)
                frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 1), tall, frameAttributes)
                visible = CFRange(location: location, length: 1)
            }
            let range = NSRange(location: location, length: visible.length)
            location += visible.length
            if isBlank(text, range: range) && !(pages.isEmpty && location >= end && isLastSegment) { continue }
            pages.append(EPUBPage(index: pages.count, range: range, frame: frame, fullPageImage: nil, usedHeight: size.height))
        }
        return pages
    }

    /// 这一段只有表格行（占位字符和换行）。
    static func isTableOnly(_ string: NSAttributedString, text: NSString, range: NSRange) -> Bool {
        guard range.length > 0, NSMaxRange(range) <= string.length else { return false }
        var hasRow = false
        for index in range.location..<NSMaxRange(range) {
            switch text.character(at: index) {
            case 0x0A, 0x20, 0x2028, 0x3000: continue
            case 0xFFFC:
                guard string.attribute(EPUBAttribute.tableRow, at: index, effectiveRange: nil) != nil else { return false }
                hasRow = true
            default:
                return false
            }
        }
        return hasRow
    }

    private static func fullPageImage(in string: NSAttributedString, range: NSRange) -> EPUBImageRun? {
        var found: EPUBImageRun?
        var hasText = false
        let text = string.string as NSString
        string.enumerateAttribute(EPUBAttribute.image, in: range, options: []) { value, subrange, _ in
            if let run = value as? EPUBImageRun, run.fullPage {
                found = run
            } else if !isBlank(text, range: subrange) {
                hasText = true
            }
        }
        return hasText ? nil : found
    }

    static func isBlank(_ text: NSString, range: NSRange) -> Bool {
        guard range.length > 0 else { return true }
        for index in range.location..<NSMaxRange(range) {
            switch text.character(at: index) {
            case 0x20, 0x0A, 0x0D, 0x09, 0x2028, 0x2029, 0x3000, 0x00A0: continue
            default: return false
            }
        }
        return true
    }
}

/// 阅读位置：第几个 spine 文件 + 文件内字符偏移。存进书的 readConfig.epubLocation（JSON）。
public struct EPUBReadingPosition: Codable, Sendable, Equatable {
    public var engine: String
    public var spine: Int
    public var offset: Int
    /// 同一个字在书的原文（替换净化、编辑正文之前）里的偏移。换了规则后按它换算 `offset`，位置不会漂移；
    /// 旧版本存的位置没有这一项，按 `offset` 用。
    public var base: Int?

    public init(spine: Int, offset: Int, base: Int? = nil) {
        engine = "native"
        self.spine = spine
        self.offset = offset
        self.base = base
    }

    public init?(json: String?) {
        guard let json, let data = json.data(using: .utf8),
              let value = try? JSONDecoder().decode(EPUBReadingPosition.self, from: data), value.engine == "native" else { return nil }
        self = value
    }

    public var json: String {
        let data = (try? JSONEncoder().encode(self)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

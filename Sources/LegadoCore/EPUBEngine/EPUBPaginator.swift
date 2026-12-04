import CoreGraphics
import CoreText
import Foundation

/// 一页：正文的字符范围 + 排好的 CTFrame；整页图片页没有 CTFrame。
public final class EPUBPage: @unchecked Sendable {
    public let index: Int
    public let range: NSRange
    public let frame: CTFrame?
    public let fullPageImage: EPUBImageRun?
    /// 本页文字实际占用的高度（上下滚动模式按它排列，章末短页不留大片空白）。
    public let usedHeight: CGFloat

    init(index: Int, range: NSRange, frame: CTFrame?, fullPageImage: EPUBImageRun?, usedHeight: CGFloat) {
        self.index = index
        self.range = range
        self.frame = frame
        self.fullPageImage = fullPageImage
        self.usedHeight = usedHeight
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
        if index == pages.count - 1 && pages.count > 1 && index > 0 {
            return min(Double(pages[index].range.location) / Double(content.length), 1)
        }
        return Double(pages[index].range.location) / Double(content.length)
    }

    public func offset(forFraction fraction: Double) -> Int {
        Int((Double(content.length) * min(max(fraction, 0), 1)).rounded(.down))
    }
}

/// 自研 EPUB 引擎（第 3 层）：CTFramesetter 分页。
/// 强制分页点（整页图片、page-break-before）把章节分成几段，每段用同一个 framesetter 连续取 CTFrame。
public enum EPUBPaginator {
    public static func layout(content: EPUBChapterContent, typesetting: EPUBTypesetting) -> EPUBChapterLayout {
        let string = content.attributedString
        let length = string.length
        let size = CGSize(width: max(typesetting.pageWidth, 40), height: max(typesetting.pageHeight, 40))
        guard length > 0 else {
            return EPUBChapterLayout(content: content, typesetting: typesetting,
                                     pages: [EPUBPage(index: 0, range: NSRange(location: 0, length: 0), frame: nil, fullPageImage: nil, usedHeight: 0)])
        }
        let framesetter = CTFramesetterCreateWithAttributedString(string as CFAttributedString)
        let path = CGPath(rect: CGRect(origin: .zero, size: size), transform: nil)
        let frameAttributes: CFDictionary? = typesetting.vertical
            ? [kCTFrameProgressionAttributeName: NSNumber(value: CTFrameProgression.rightToLeft.rawValue)] as CFDictionary
            : nil
        let text = string.string as NSString
        var cuts = content.breaks.filter { $0 > 0 && $0 < length }
        cuts.append(length)
        var pages: [EPUBPage] = []
        var segmentStart = 0
        for segmentEnd in Array(Set(cuts)).sorted() where segmentEnd > segmentStart {
            // 整页图片段
            if let image = fullPageImage(in: string, range: NSRange(location: segmentStart, length: segmentEnd - segmentStart)) {
                pages.append(EPUBPage(index: pages.count, range: NSRange(location: segmentStart, length: segmentEnd - segmentStart),
                                      frame: nil, fullPageImage: image, usedHeight: size.height))
                segmentStart = segmentEnd
                continue
            }
            var location = segmentStart
            var guardCount = 0
            while location < segmentEnd && guardCount < 100_000 {
                guardCount += 1
                var frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: segmentEnd - location), path, frameAttributes)
                var visible = CTFrameGetVisibleStringRange(frame)
                if visible.length <= 0 {
                    // 一行比整页还高（极少见）：放宽高度排一行，绘制时超出部分被裁掉，不会卡死。
                    let tall = CGPath(rect: CGRect(x: 0, y: 0, width: size.width, height: size.height * 4), transform: nil)
                    frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 1), tall, frameAttributes)
                    visible = CFRange(location: location, length: 1)
                }
                let range = NSRange(location: location, length: visible.length)
                location += visible.length
                if isBlank(text, range: range) && !(pages.isEmpty && location >= segmentEnd && segmentEnd == length) {
                    continue
                }
                pages.append(EPUBPage(index: pages.count, range: range, frame: frame, fullPageImage: nil,
                                      usedHeight: usedHeight(frame, height: size.height, vertical: typesetting.vertical)))
            }
            segmentStart = segmentEnd
        }
        if pages.isEmpty {
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: length), path, frameAttributes)
            pages.append(EPUBPage(index: 0, range: NSRange(location: 0, length: length), frame: frame, fullPageImage: nil, usedHeight: size.height))
        }
        // 空白页被跳过时，后一页的起点前移到前一页末尾，保证每个偏移都有所属页。
        var normalized: [EPUBPage] = []
        for (index, page) in pages.enumerated() {
            let start = index == 0 ? 0 : page.range.location
            let end = index == pages.count - 1 ? length : NSMaxRange(page.range)
            normalized.append(EPUBPage(index: index, range: NSRange(location: start, length: max(end - start, 0)),
                                       frame: page.frame, fullPageImage: page.fullPageImage, usedHeight: page.usedHeight))
        }
        // 相邻页首尾衔接
        for index in normalized.indices.dropFirst() {
            let previous = normalized[index - 1]
            let current = normalized[index]
            if NSMaxRange(previous.range) != current.range.location {
                normalized[index - 1] = EPUBPage(index: previous.index,
                                                 range: NSRange(location: previous.range.location, length: current.range.location - previous.range.location),
                                                 frame: previous.frame, fullPageImage: previous.fullPageImage, usedHeight: previous.usedHeight)
            }
        }
        return EPUBChapterLayout(content: content, typesetting: typesetting, pages: normalized)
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

    private static func usedHeight(_ frame: CTFrame, height: CGFloat, vertical: Bool) -> CGFloat {
        guard !vertical, let lines = CTFrameGetLines(frame) as? [CTLine], let last = lines.last else { return height }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        var descent: CGFloat = 0
        _ = CTLineGetTypographicBounds(last, nil, &descent, nil)
        return min(max(height - (origins[lines.count - 1].y - descent), 1), height)
    }
}

/// 阅读位置：第几个 spine 文件 + 文件内字符偏移。存进书的 readConfig.epubLocation（JSON）。
public struct EPUBReadingPosition: Codable, Sendable, Equatable {
    public var engine: String
    public var spine: Int
    public var offset: Int

    public init(spine: Int, offset: Int) {
        engine = "native"
        self.spine = spine
        self.offset = offset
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

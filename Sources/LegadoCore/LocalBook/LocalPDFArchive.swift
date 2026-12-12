// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Core/PDF/LocalPDFArchive.swift (opening, metadata, bookmarks as a flat table of contents);
// adapted for 墨卷 (Legado iOS): the cover is drawn with Core Graphics so this file builds for iOS and macOS.
// See THIRD_PARTY_NOTICES.md.

import CoreGraphics
import Foundation
import ImageIO
@preconcurrency import PDFKit

public struct LocalPDFImportInfo: Equatable, Sendable {
    public let title: String
    public let author: String
    public let pageCount: Int
    public let sections: [LocalFixedPageSection]
}

public enum LocalPDFArchiveError: Error, LocalizedError, Equatable, Sendable {
    case invalidFileType
    case cannotReadDocument
    case passwordProtected
    case noPagesFound

    public var errorDescription: String? {
        switch self {
        case .invalidFileType: "不支持的 PDF 格式"
        case .cannotReadDocument: "无法读取 PDF 文件，文件可能已损坏"
        case .passwordProtected: "这个 PDF 有密码保护，目前无法打开"
        case .noPagesFound: "PDF 中没有页面"
        }
    }
}

// MARK: - Local PDF document
//
// 用 PDFKit 读用户导入的 PDF：书名作者、页数，以及 PDF 自带的书签（大纲）展平成目录。
// PDF 整本是一个「文档」，页码是全书的绝对页码（「第 137 / 500 页」），目录项只是跳转点。

public enum LocalPDFArchive {
    public static let allowedExtensions: Set<String> = ["pdf"]

    public static func supports(_ url: URL) -> Bool {
        allowedExtensions.contains(url.pathExtension.lowercased())
    }

    /// 文件开头是不是 PDF（`%PDF-`）。
    public static func isPDF(header data: Data) -> Bool {
        data.prefix(1_024).range(of: Data("%PDF-".utf8)) != nil
    }

    public static func openDocument(at url: URL) throws -> PDFDocument {
        guard supports(url) else { throw LocalPDFArchiveError.invalidFileType }
        guard let document = PDFDocument(url: url) else { throw LocalPDFArchiveError.cannotReadDocument }
        // 加密的 PDF 能打开但每页都是空白：导入时就说清楚，不给用户一本空白书。
        guard !document.isLocked else { throw LocalPDFArchiveError.passwordProtected }
        guard document.pageCount > 0 else { throw LocalPDFArchiveError.noPagesFound }
        return document
    }

    /// 书名取文件名（PDF 自带的 /Title 往往是「Microsoft Word - 文档1」之类），文件名不可用时才用 /Title；作者取 /Author。
    public static func inspect(url: URL, fallbackTitle: String? = nil) throws -> LocalPDFImportInfo {
        let document = try openDocument(at: url)
        let attributes = document.documentAttributes ?? [:]
        let filenameTitle = cleanTitle(fallbackTitle ?? url.deletingPathExtension().lastPathComponent)
        let embeddedTitle = string(attributes[PDFDocumentAttribute.titleAttribute])
        let embeddedAuthor = string(attributes[PDFDocumentAttribute.authorAttribute])
        let title = filenameTitle.isEmpty ? embeddedTitle : filenameTitle
        return LocalPDFImportInfo(
            title: title.isEmpty ? url.deletingPathExtension().lastPathComponent : title,
            author: embeddedAuthor,
            pageCount: document.pageCount,
            sections: sections(in: document)
        )
    }

    /// PDF 的书签树按深度优先展平成跳转点；下级用两个数字空格缩进，目录仍看得出层级。
    /// 指不到页面的书签丢掉（目录里点了没反应）。
    public static func sections(in document: PDFDocument) -> [LocalFixedPageSection] {
        guard let root = document.outlineRoot else { return [] }
        var result: [LocalFixedPageSection] = []
        var stack: [(node: PDFOutline, depth: Int)] = []
        for index in stride(from: root.numberOfChildren - 1, through: 0, by: -1) {
            if let child = root.child(at: index) { stack.append((child, 0)) }
        }
        while let (node, depth) = stack.popLast() {
            if let pageIndex = pageIndex(of: node, in: document) {
                let label = (node.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty {
                    let indent = String(repeating: "\u{2007}\u{2007}", count: min(depth, 4))
                    result.append(LocalFixedPageSection(title: indent + label, startPage: pageIndex))
                }
            }
            for index in stride(from: node.numberOfChildren - 1, through: 0, by: -1) {
                if let child = node.child(at: index) { stack.append((child, depth + 1)) }
            }
        }
        return result
    }

    /// 封面：第一页画成 PNG（宽 360 点 × 2 倍）。
    public static func coverImageData(from url: URL) -> Data? {
        guard let document = try? openDocument(at: url), let page = document.page(at: 0),
              let image = renderThumbnail(page, pixelWidth: 720) else { return nil }
        return pngData(image)
    }

    /// 用 Core Graphics 把一页画成位图（白纸底），处理页面自带的旋转。
    static func renderThumbnail(_ page: PDFPage, pixelWidth: Int) -> CGImage? {
        guard let pageRef = page.pageRef else { return nil }
        let box = pageRef.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0, pixelWidth > 0 else { return nil }
        let quarterTurned = abs(pageRef.rotationAngle) % 180 == 90
        let displayWidth = quarterTurned ? box.height : box.width
        let displayHeight = quarterTurned ? box.width : box.height
        let width = pixelWidth
        let height = max(1, Int((CGFloat(width) * displayHeight / displayWidth).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // getDrawingTransform 只会缩小，不会放大：给它不大于页面的矩形，其余的放大在这里做。
        let upscale = max(1, CGFloat(width) / displayWidth)
        context.scaleBy(x: upscale, y: upscale)
        let rect = CGRect(x: 0, y: 0, width: CGFloat(width) / upscale, height: CGFloat(height) / upscale)
        context.concatenate(pageRef.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(pageRef)
        return context.makeImage()
    }

    static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: 文字层（搜索、朗读）

    /// PDF 有没有文字层：前几页里有一页抽得出文字就算有（扫描版 PDF 每页只是一张图，没有文字可搜、可读）。
    public static func hasTextLayer(_ document: PDFDocument, samplePages: Int = 12) -> Bool {
        let count = min(document.pageCount, max(samplePages, 1))
        for index in 0..<count {
            let text = document.page(at: index)?.string ?? ""
            if text.contains(where: { !$0.isWhitespace }) { return true }
        }
        return false
    }

    public static func hasTextLayer(at url: URL) -> Bool {
        guard let document = try? openDocument(at: url) else { return false }
        return hasTextLayer(document)
    }

    /// 一页的文字（朗读用）：PDF 每行末尾都是硬换行，把同一段里被折断的行接起来（见 `readableText`）。
    /// 这一页没有文字（插图、扫描页）时是空字符串；页码越界或打不开时为 nil。
    public static func pageText(at url: URL, page: Int) -> String? {
        guard let document = try? openDocument(at: url), page >= 0, page < document.pageCount else { return nil }
        return readableText(document.page(at: page)?.string ?? "")
    }

    /// 结尾是这些字符的行是一段的结尾；别的行和下一行接起来。
    private static let paragraphEndings: Set<Character> = ["。", "！", "？", "…", "」", "』", "”", "：", "；", ".", "!", "?", ":", ";", "\""]

    /// 把 PDF 抽出的文字整理成段落：去掉每行首尾空白和空行，同一段里折断的行接起来
    /// （英文单词之间补一个空格，中文直接相连），行尾是句号、问号、引号等时另起一段。
    public static func readableText(_ raw: String) -> String {
        let lines = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var paragraphs: [String] = []
        var current = ""
        for line in lines {
            if current.isEmpty {
                current = line
            } else if let last = current.last, let first = line.first, last.isASCII, last.isLetter || last == ",", first.isASCII, first.isLetter {
                current += " " + line
            } else {
                current += line
            }
            if let last = current.last, paragraphEndings.contains(last) {
                paragraphs.append(current)
                current = ""
            }
        }
        if !current.isEmpty { paragraphs.append(current) }
        return paragraphs.joined(separator: "\n")
    }

    /// 全书搜索的一处结果：第几页（从 0 开始），这一处前后的一小段文字，关键字在这段文字里的位置（UTF-16）。
    public struct SearchHit: Equatable, Hashable, Sendable {
        public let page: Int
        public let snippet: String
        public let matchLocation: Int
        public let matchLength: Int

        public var match: NSRange { NSRange(location: matchLocation, length: matchLength) }

        public init(page: Int, snippet: String, match: NSRange) {
            self.page = page
            self.snippet = snippet
            self.matchLocation = match.location
            self.matchLength = match.length
        }
    }

    /// 在整本 PDF 的文字层里找 `query`（不分大小写、全半角），按页码顺序，最多 `limit` 处。取消时停下，返回已经找到的。
    public static func search(_ query: String, in url: URL, limit: Int = 300) throws -> [SearchHit] {
        let document = try openDocument(at: url)
        return search(query, in: document, limit: limit)
    }

    public static func search(_ query: String, in document: PDFDocument, limit: Int = 300) -> [SearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, limit > 0 else { return [] }
        var hits: [SearchHit] = []
        for index in 0..<document.pageCount {
            if Task.isCancelled { break }
            guard let raw = document.page(at: index)?.string, !raw.isEmpty else { continue }
            // 搜索和显示都在折好行的文字上做：关键字跨行时也找得到。
            let text = readableText(raw) as NSString
            var searchRange = NSRange(location: 0, length: text.length)
            while searchRange.length > 0 {
                let found = text.range(of: needle, options: [.caseInsensitive, .widthInsensitive], range: searchRange)
                guard found.location != NSNotFound else { break }
                hits.append(snippetHit(page: index, text: text, match: found))
                if hits.count >= limit { return hits }
                let next = NSMaxRange(found)
                searchRange = NSRange(location: next, length: text.length - next)
            }
        }
        return hits
    }

    private static func snippetHit(page: Int, text: NSString, match: NSRange) -> SearchHit {
        let start = max(0, match.location - 20)
        let end = min(text.length, NSMaxRange(match) + 40)
        // 不切在代理对中间。
        let range = text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        let piece = text.substring(with: range).replacingOccurrences(of: "\n", with: " ")
        let prefix = range.location > 0 ? "…" : ""
        let suffix = NSMaxRange(range) < text.length ? "…" : ""
        let snippet = prefix + piece + suffix
        let location = (prefix as NSString).length + (match.location - range.location)
        return SearchHit(page: page, snippet: snippet, match: NSRange(location: location, length: match.length))
    }

    private static func pageIndex(of outline: PDFOutline, in document: PDFDocument) -> Int? {
        // 大多数书签带目标位置，有的带等价的 GoTo 动作。
        let page = outline.destination?.page ?? (outline.action as? PDFActionGoTo)?.destination.page
        guard let page else { return nil }
        let index = document.index(for: page)
        return index >= 0 && index < document.pageCount ? index : nil
    }

    private static func string(_ value: Any?) -> String {
        ((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanTitle(_ title: String) -> String {
        // 没有文件名的分享内容会用生成的名字暂存；纯 UUID 不是书名，交给 PDF 自带的书名。
        guard UUID(uuidString: title) == nil else { return "" }
        return title
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n-,"))
    }
}

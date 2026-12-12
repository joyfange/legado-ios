import CoreFoundation
import Foundation
import SwiftSoup

/// 单个 HTML / HTM / XHTML 文件导入时转成 EPUB 3，之后和真正的 EPUB 走同一条导入、阅读路径。
///
/// · 一级、二级标题（`<h1>`、`<h2>`）各开一章，并组成两级目录（和 Markdown 一样）；没有这两级标题时整篇一章。
/// · 保留段落、标题、强调、列表、表格、引用、代码等基本格式；去掉 script、style、表单、iframe 等。
/// · 图片只收 data: 内嵌图片和文件旁边能找到的本地图片，网络图片丢掉。站内链接去掉，外部链接保留。
/// · 编码：BOM，其次 `<meta charset>` / `<meta http-equiv content="…; charset=…">` / XML 声明里写的编码，
///   没写或按它解不出时用 UTF-8，再不行试 GB18030。
/// · 书名用 `<title>`，没有就用第一个 `<h1>`，再没有用文件名；作者用 `<meta name="author">`。
enum HTMLEPUBConverter {
    enum ConversionError: Error, LocalizedError, Sendable {
        case unreadableEncoding
        case empty

        var errorDescription: String? {
            switch self {
            case .unreadableEncoding: "无法识别这个网页文件的编码"
            case .empty: "这个网页文件没有正文"
            }
        }
    }

    /// 不进书的元素。
    static let removedSelector = "script, style, noscript, template, iframe, frame, frameset, object, embed, applet, "
        + "form, input, button, select, textarea, link, meta, base, audio, video, source, track, canvas"

    /// 把 `source` 转成 EPUB 写到 `destination`。`fallbackTitle` 是文件里没有书名时用的书名（原文件名）。
    static func convert(source: URL, to destination: URL, fallbackTitle: String) throws {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard let text = decode(data) else { throw ConversionError.unreadableEncoding }
        let document = try SwiftSoup.parse(text)

        let author = (try? document.select("meta[name=author]").first()?.attr("content"))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let language = (try? document.select("html").first()?.attr("lang"))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pageTitle = ((try? document.title()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let firstHeading = ((try? document.select("h1").first()?.text()) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var title = pageTitle.isEmpty ? firstHeading : pageTitle
        if title.isEmpty { title = fallbackTitle }

        guard let body = document.body() else { throw ConversionError.empty }
        for element in try body.select(removedSelector).array() {
            try element.remove()
        }
        var images = MarkdownEPUBConverter.Converter(baseDirectory: source.deletingLastPathComponent())
        try prepare(body: body, images: &images)

        let chapters = try split(body: body, bookTitle: title)
        guard !chapters.isEmpty else { throw ConversionError.empty }
        try MarkdownEPUBConverter.write(chapters: chapters, images: images.images, title: title,
                                        author: (author?.isEmpty ?? true) ? nil : author,
                                        language: (language?.isEmpty ?? true) ? nil : language,
                                        identifier: "urn:sha256:" + EPUBPackageArchive.sha256(data), to: destination)
    }

    // MARK: Text

    static func decode(_ data: Data) -> String? {
        var value: String?
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { value = String(data: data.dropFirst(3), encoding: .utf8) }
        else if data.starts(with: [0xFF, 0xFE]) { value = String(data: data, encoding: .utf16LittleEndian) }
        else if data.starts(with: [0xFE, 0xFF]) { value = String(data: data, encoding: .utf16BigEndian) }
        else {
            if let name = declaredCharset(data), let encoding = encoding(named: name) {
                value = String(data: data, encoding: encoding)
            }
            if value == nil { value = String(data: data, encoding: .utf8) }
            if value == nil { value = String(data: data, encoding: gb18030) }
        }
        guard var text = value else { return nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    static var gb18030: String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    }

    /// 文件开头写的编码名（`<meta charset>`、`http-equiv` 的 content、XML 声明），没写时为 nil。
    static func declaredCharset(_ data: Data) -> String? {
        // 编码声明都是 ASCII：按 Latin-1 读开头一段，任何字节都能读出来。
        guard let head = String(data: data.prefix(4096), encoding: .isoLatin1) else { return nil }
        let patterns = [
            #"<meta[^>]*?charset\s*=\s*["']?\s*([A-Za-z0-9_.:\-]+)"#,
            #"<\?xml[^>]*?encoding\s*=\s*["']\s*([A-Za-z0-9_.:\-]+)"#
        ]
        let range = NSRange(location: 0, length: (head as NSString).length)
        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = expression.firstMatch(in: head, range: range), match.numberOfRanges > 1 else { continue }
            let name = (head as NSString).substring(with: match.range(at: 1))
            if !name.isEmpty { return name }
        }
        return nil
    }

    /// 编码名换成 `String.Encoding`；GB2312 / GBK 一律按它们的超集 GB18030 读。
    static func encoding(named name: String) -> String.Encoding? {
        let lower = name.lowercased()
        if ["gb2312", "gbk", "gb18030", "x-gbk", "cp936", "windows-936", "euc-cn"].contains(lower) { return gb18030 }
        if ["utf-8", "utf8"].contains(lower) { return .utf8 }
        let value = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard value != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(value))
    }

    // MARK: Body

    /// 图片收进书里（或丢掉），站内链接去掉，事件属性去掉。
    private static func prepare(body: Element, images: inout MarkdownEPUBConverter.Converter) throws {
        for image in try body.select("img").array() {
            let src = try image.attr("src").trimmingCharacters(in: .whitespacesAndNewlines)
            if !src.isEmpty, let href = images.embedImage(src) {
                _ = try image.attr("src", "../" + href)
                _ = try image.removeAttr("srcset")
            } else {
                try image.remove()
            }
        }
        for link in try body.select("a[href]").array() {
            let href = try link.attr("href").trimmingCharacters(in: .whitespacesAndNewlines)
            if !MarkdownEPUBConverter.Converter.isExternal(href) {
                _ = try link.removeAttr("href")
            }
        }
        for element in try body.getAllElements().array() {
            guard let attributes = element.getAttributes() else { continue }
            let handlers = attributes.asList().map { $0.getKey() }.filter { $0.lowercased().hasPrefix("on") }
            for key in handlers {
                _ = try element.removeAttr(key)
            }
        }
    }

    /// 按 `<h1>` / `<h2>` 切章。标题包在 div、section 等里面时拆开外层，按文档顺序切。
    private static func split(body: Element, bookTitle: String) throws -> [MarkdownEPUBConverter.Chapter] {
        var splitter = Splitter()
        if try body.select("h1, h2").first() == nil {
            splitter.leading = try body.html()
        } else {
            try splitter.walk(body)
        }
        var chapters: [MarkdownEPUBConverter.Chapter] = []
        if hasContent(splitter.leading) {
            chapters.append(MarkdownEPUBConverter.Chapter(title: bookTitle, level: 1,
                                                          html: MarkdownEPUBConverter.Converter.xhtml(splitter.leading)))
        }
        for part in splitter.parts {
            let title = part.title.isEmpty ? "第\(chapters.count + 1)章" : part.title
            chapters.append(MarkdownEPUBConverter.Chapter(title: title, level: part.level,
                                                          html: MarkdownEPUBConverter.Converter.xhtml(part.html)))
        }
        return chapters
    }

    /// 一段 HTML 有没有能读的东西（文字或图片）。
    private static func hasContent(_ html: String) -> Bool {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let fragment = try? SwiftSoup.parseBodyFragment(html), let body = fragment.body() else { return false }
        let text = ((try? body.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return true }
        return ((try? body.select("img").array().count) ?? 0) > 0
    }

    private struct Splitter {
        struct Part {
            var title: String
            var level: Int
            var html: String
        }

        /// 第一个标题之前的内容。
        var leading = ""
        var parts: [Part] = []

        mutating func walk(_ element: Element) throws {
            for node in element.getChildNodes() {
                if let child = node as? Element {
                    let tag = child.tagName().lowercased()
                    if tag == "h1" || tag == "h2" {
                        let title = try child.text().trimmingCharacters(in: .whitespacesAndNewlines)
                        let html = try child.outerHtml()
                        parts.append(Part(title: title, level: tag == "h1" ? 1 : 2, html: html))
                        continue
                    }
                    if try child.select("h1, h2").first() != nil {
                        try walk(child)
                        continue
                    }
                }
                let html = try node.outerHtml()
                append(html)
            }
        }

        private mutating func append(_ html: String) {
            if parts.isEmpty {
                leading += html
            } else {
                parts[parts.count - 1].html += html
            }
        }
    }
}

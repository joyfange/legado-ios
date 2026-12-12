import CoreFoundation
import Foundation
import SwiftSoup

/// Markdown（.md / .markdown）导入时转成 EPUB 3，之后和真正的 EPUB 走同一条导入、阅读路径。
///
/// 一级、二级标题（`#`、`##`，以及 `===` / `---` 下划线式标题）各开一章，并组成两级目录；
/// 支持段落、强调 / 加粗 / 删除线、行内代码、代码块、引用、有序 / 无序列表（可嵌套）、分隔线、
/// 表格、链接和图片。图片只收 data: 内嵌图片和文件旁边能找到的本地图片，网络图片丢掉（只留替代文字）。
/// 开头的 YAML front matter（`title:`、`author:`）作为书名、作者。
enum MarkdownEPUBConverter {
    enum ConversionError: Error, LocalizedError, Sendable {
        case unreadableEncoding
        case empty

        var errorDescription: String? {
            switch self {
            case .unreadableEncoding: "无法识别这个 Markdown 文件的编码"
            case .empty: "这个 Markdown 文件没有正文"
            }
        }
    }

    struct Chapter {
        var title: String
        var level: Int
        var html: String
    }

    struct Image {
        var href: String
        var mediaType: String
        var data: Data
    }

    static let stylesheet = """
        body { line-height: 1.6; }
        h1, h2, h3, h4, h5, h6 { line-height: 1.3; }
        pre { white-space: pre-wrap; word-wrap: break-word; font-family: monospace; font-size: 0.9em; padding: 0.6em; background-color: rgba(127,127,127,0.12); border-radius: 4px; }
        code { font-family: monospace; font-size: 0.92em; }
        blockquote { margin: 0.8em 0 0.8em 0.4em; padding-left: 0.8em; border-left: 3px solid rgba(127,127,127,0.5); }
        table { border-collapse: collapse; margin: 0.8em 0; }
        th, td { border: 1px solid rgba(127,127,127,0.5); padding: 0.2em 0.5em; }
        img { max-width: 100%; }
        del { text-decoration: line-through; }

        """

    /// 把 `source` 转成 EPUB 写到 `destination`。`fallbackTitle` 是没有 front matter 书名时用的书名（原文件名）。
    static func convert(source: URL, to destination: URL, fallbackTitle: String) throws {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard let text = decode(data) else { throw ConversionError.unreadableEncoding }
        var converter = Converter(baseDirectory: source.deletingLastPathComponent())
        let (front, body) = frontMatter(text)
        let chapters = converter.chapters(body, fallbackTitle: front["title"] ?? fallbackTitle)
        guard !chapters.isEmpty else { throw ConversionError.empty }
        let title = (front["title"].flatMap { $0.isEmpty ? nil : $0 }) ?? fallbackTitle
        try write(chapters: chapters, images: converter.images, title: title, author: front["author"],
                  language: front["lang"] ?? front["language"],
                  identifier: "urn:sha256:" + EPUBPackageArchive.sha256(data), to: destination)
    }

    // MARK: Text

    static func decode(_ data: Data) -> String? {
        var value: String?
        if data.starts(with: [0xFF, 0xFE]) { value = String(data: data, encoding: .utf16LittleEndian) }
        else if data.starts(with: [0xFE, 0xFF]) { value = String(data: data, encoding: .utf16BigEndian) }
        else {
            let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            value = String(data: data, encoding: .utf8) ?? String(data: data, encoding: gb18030)
        }
        guard var text = value else { return nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// 开头 `---` 包住的 YAML：只取简单的 `key: value`。
    static func frontMatter(_ text: String) -> ([String: String], String) {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: {
                  let line = $0.trimmingCharacters(in: .whitespaces)
                  return line == "---" || line == "..."
              }) else { return ([:], text) }
        var values: [String: String] = [:]
        for line in lines[1..<end] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, let last = value.last,
               (first == "\"" && last == "\"") || (first == "'" && last == "'") {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty, !value.isEmpty, values[key] == nil { values[key] = value }
        }
        return (values, lines[(end + 1)...].joined(separator: "\n"))
    }

    // MARK: Package

    /// 打包成 EPUB（HTML 转换也用它）。
    static func write(chapters: [Chapter], images: [Image], title: String, author: String?,
                              language: String?, identifier: String, to url: URL) throws {
        let escape = MOBIMarkupNormalizer.escaped
        let lang = language ?? (title.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF } ? "zh" : "und")
        var entries: [EPUBPackageArchive.Entry] = []
        var manifest = """
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="css" href="style/markdown.css" media-type="text/css"/>

            """
        var spine = ""
        for (index, chapter) in chapters.enumerated() {
            let id = String(format: "c%04d", index + 1)
            let href = "text/\(id).xhtml"
            entries.append(.text("OPS/" + href, """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE html>
                <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="\(escape(lang))" lang="\(escape(lang))">
                <head><meta charset="UTF-8"/><title>\(escape(chapter.title))</title><link rel="stylesheet" type="text/css" href="../style/markdown.css"/></head>
                <body>\(chapter.html)</body>
                </html>

                """))
            manifest += "    <item id=\"\(id)\" href=\"\(href)\" media-type=\"application/xhtml+xml\"/>\n"
            spine += "    <itemref idref=\"\(id)\"/>\n"
        }
        for (index, image) in images.enumerated() {
            manifest += "    <item id=\"img\(index + 1)\" href=\"\(escape(image.href))\" media-type=\"\(image.mediaType)\"/>\n"
            entries.append(.data("OPS/" + image.href, image.data))
        }

        // 目录：一级标题下面挂它后面的二级标题。
        struct TOCNode { var title: String; var href: String; var children: [TOCNode] }
        var toc: [TOCNode] = []
        for (index, chapter) in chapters.enumerated() {
            let node = TOCNode(title: chapter.title, href: String(format: "text/c%04d.xhtml", index + 1), children: [])
            if chapter.level >= 2, !toc.isEmpty, chapters[..<index].contains(where: { $0.level == 1 }) {
                toc[toc.count - 1].children.append(node)
            } else {
                toc.append(node)
            }
        }
        func list(_ nodes: [TOCNode]) -> String {
            "<ol>" + nodes.map {
                "<li><a href=\"\(escape($0.href))\">\(escape($0.title))</a>" + ($0.children.isEmpty ? "" : list($0.children)) + "</li>"
            }.joined() + "</ol>"
        }
        entries.append(.text("OPS/nav.xhtml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="\(escape(lang))" lang="\(escape(lang))">
            <head><title>\(escape(title))</title></head>
            <body><nav epub:type="toc" id="toc">\(list(toc))</nav></body>
            </html>

            """))
        entries.append(.text("OPS/style/markdown.css", stylesheet))
        let creator = author.flatMap { $0.isEmpty ? nil : "    <dc:creator id=\"creator1\">\(escape($0))</dc:creator>\n" } ?? ""
        entries.append(.text("OPS/package.opf", """
            <?xml version="1.0" encoding="UTF-8"?>
            <package version="3.0" unique-identifier="bookid" xmlns="http://www.idpf.org/2007/opf" xml:lang="\(escape(lang))">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="bookid">\(escape(identifier))</dc:identifier>
                <dc:title>\(escape(title))</dc:title>
                <dc:language>\(escape(lang))</dc:language>
            \(creator)    <meta property="dcterms:modified">\(EPUBPackageArchive.modifiedTimestamp())</meta>
              </metadata>
              <manifest>
            \(manifest)  </manifest>
              <spine>
            \(spine)  </spine>
            </package>

            """))
        entries.append(.text("META-INF/container.xml", EPUBPackageArchive.containerXML))
        try EPUBPackageArchive.write(entries, to: url)
    }

    // MARK: Markdown → HTML

    struct Converter {
        let baseDirectory: URL
        var images: [Image] = []
        private var imageByKey: [String: String] = [:]

        init(baseDirectory: URL) { self.baseDirectory = baseDirectory }

        /// 按一级、二级标题切章。标题之前的内容单独成一章，章名用书名。
        mutating func chapters(_ text: String, fallbackTitle: String) -> [Chapter] {
            let lines = text.components(separatedBy: "\n")
            var result: [Chapter] = []
            var current: (title: String, level: Int, lines: [String])? = nil
            var leading: [String] = []
            var inFence: String? = nil
            var index = 0

            func flush(_ chapter: (title: String, level: Int, lines: [String])?, into result: inout [Chapter], converter: inout Converter) {
                guard let chapter else { return }
                let heading = "<h\(chapter.level)>\(converter.inline(chapter.title))</h\(chapter.level)>"
                let body = converter.blocks(chapter.lines)
                let plain = Converter.plainTitle(chapter.title)
                result.append(Chapter(title: plain.isEmpty ? fallbackTitle : plain, level: chapter.level,
                                      html: Converter.xhtml(heading + body)))
            }

            while index < lines.count {
                let line = lines[index]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if let fence = inFence {
                    if trimmed.hasPrefix(fence) { inFence = nil }
                } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    inFence = String(trimmed.prefix(3))
                } else if let heading = Converter.atxHeading(line), heading.level <= 2 {
                    if current == nil {
                        let intro = leading
                        if !intro.joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let html = blocks(intro)
                            result.append(Chapter(title: fallbackTitle, level: 1, html: Converter.xhtml(html)))
                        }
                    } else {
                        flush(current, into: &result, converter: &self)
                    }
                    current = (heading.text, heading.level, [])
                    index += 1
                    continue
                } else if index + 1 < lines.count, !trimmed.isEmpty, Converter.indent(of: line) < 4,
                          Converter.atxHeading(line) == nil, Converter.listMarker(line) == nil,
                          !trimmed.hasPrefix(">"), !trimmed.hasPrefix("|"), !Converter.isRule(line),
                          let level = Converter.setextLevel(lines[index + 1]),
                          // 下划线式标题只在段落开头（上一行空）时算，免得把列表、表格后的 --- 当成标题。
                          index == 0 || lines[index - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                    if current == nil {
                        if !leading.joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            result.append(Chapter(title: fallbackTitle, level: 1, html: Converter.xhtml(blocks(leading))))
                        }
                    } else {
                        flush(current, into: &result, converter: &self)
                    }
                    current = (trimmed, level, [])
                    index += 2
                    continue
                }
                if current != nil { current!.lines.append(line) } else { leading.append(line) }
                index += 1
            }
            if current != nil {
                flush(current, into: &result, converter: &self)
            } else if !leading.joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.append(Chapter(title: fallbackTitle, level: 1, html: Converter.xhtml(blocks(leading))))
            }
            return result
        }

        // MARK: Blocks

        static func atxHeading(_ line: String) -> (level: Int, text: String)? {
            guard indent(of: line) < 4 else { return nil }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let level = trimmed.prefix(while: { $0 == "#" }).count
            guard (1...6).contains(level) else { return nil }
            let rest = trimmed.dropFirst(level)
            guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
            var text = rest.trimmingCharacters(in: .whitespaces)
            // 结尾的 ### 去掉
            if let range = text.range(of: #"\s+#+$"#, options: .regularExpression) { text.removeSubrange(range) }
            else if text.allSatisfy({ $0 == "#" }) { text = "" }
            return (level, text)
        }

        static func setextLevel(_ line: String) -> Int? {
            guard indent(of: line) < 4 else { return nil }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
            if trimmed.allSatisfy({ $0 == "-" }), trimmed.count >= 2 { return 2 }
            return nil
        }

        static func indent(of line: String) -> Int {
            var count = 0
            for character in line {
                if character == " " { count += 1 } else if character == "\t" { count += 4 - count % 4 } else { break }
            }
            return count
        }

        /// 去掉前面最多 `width` 列空白。
        static func dedent(_ line: String, by width: Int) -> String {
            var removed = 0
            var index = line.startIndex
            while index < line.endIndex, removed < width {
                if line[index] == " " { removed += 1 } else if line[index] == "\t" { removed += 4 - removed % 4 } else { break }
                index = line.index(after: index)
            }
            return String(line[index...])
        }

        static func isRule(_ line: String) -> Bool {
            guard indent(of: line) < 4 else { return false }
            let compact = line.filter { $0 != " " && $0 != "\t" }
            guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
            return compact.allSatisfy { $0 == first }
        }

        typealias ListMarker = (ordered: Bool, start: Int, contentIndent: Int, markerIndent: Int, content: String)

        /// 列表项标记：是否有序、起始序号、内容开始的列、标记所在的列、标记后面的内容。
        static func listMarker(_ line: String) -> ListMarker? {
            let lead = indent(of: line)
            let body = dedent(line, by: lead)
            let markerLength: Int
            let ordered: Bool
            var start = 1
            if let first = body.first, "-*+".contains(first) {
                markerLength = 1
                ordered = false
            } else {
                let digits = body.prefix(while: { $0.isASCII && $0.isNumber })
                guard (1...9).contains(digits.count) else { return nil }
                let after = body.dropFirst(digits.count)
                guard let delimiter = after.first, delimiter == "." || delimiter == ")" else { return nil }
                markerLength = digits.count + 1
                ordered = true
                start = Int(digits) ?? 1
            }
            let rest = body.dropFirst(markerLength)
            guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
            let spaces = rest.prefix(while: { $0 == " " }).count
            let gap = rest.isEmpty ? 1 : (spaces >= 1 && spaces <= 4 ? spaces : 1)
            let content = String(rest).trimmingCharacters(in: .whitespaces)
            return (ordered, start, lead + markerLength + gap, lead, content)
        }

        static func isTableSeparator(_ line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.contains("-"), trimmed.contains("|") || trimmed.hasPrefix(":") || trimmed.hasPrefix("-") else { return false }
            let cells = tableCells(trimmed)
            guard !cells.isEmpty else { return false }
            return cells.allSatisfy { cell in
                let value = cell.trimmingCharacters(in: .whitespaces)
                return !value.isEmpty && value.allSatisfy { $0 == "-" || $0 == ":" } && value.contains("-")
            }
        }

        static func tableCells(_ line: String) -> [String] {
            var value = line.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("|") { value.removeFirst() }
            if value.hasSuffix("|"), !value.hasSuffix("\\|") { value.removeLast() }
            var cells: [String] = []
            var current = ""
            var escaped = false
            for character in value {
                if escaped { current.append(character); escaped = false; continue }
                if character == "\\" { escaped = true; current.append(character); continue }
                if character == "|" { cells.append(current); current = "" } else { current.append(character) }
            }
            cells.append(current)
            return cells.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\|", with: "|") }
        }

        mutating func blocks(_ lines: [String]) -> String {
            var html = ""
            var paragraph: [String] = []
            var index = 0

            func closeParagraph(_ html: inout String, _ converter: inout Converter) {
                guard !paragraph.isEmpty else { return }
                var parts: [String] = []
                for (offset, line) in paragraph.enumerated() {
                    var text = line.trimmingCharacters(in: .whitespaces)
                    let last = offset == paragraph.count - 1
                    var hardBreak = false
                    if !last, line.hasSuffix("  ") { hardBreak = true }
                    if !last, text.hasSuffix("\\") { text.removeLast(); hardBreak = true }
                    parts.append(converter.inline(text) + (hardBreak ? "<br/>" : ""))
                }
                html += "<p>" + parts.joined(separator: "\n") + "</p>"
                paragraph = []
            }

            while index < lines.count {
                let line = lines[index]
                let trimmed = line.trimmingCharacters(in: .whitespaces)

                if trimmed.isEmpty {
                    closeParagraph(&html, &self)
                    index += 1
                    continue
                }
                // 代码块（围栏）
                if Converter.indent(of: line) < 4, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    closeParagraph(&html, &self)
                    let fenceCharacter = trimmed.first!
                    let fenceLength = trimmed.prefix(while: { $0 == fenceCharacter }).count
                    let fence = String(repeating: String(fenceCharacter), count: fenceLength)
                    let fenceIndent = Converter.indent(of: line)
                    var code: [String] = []
                    index += 1
                    while index < lines.count {
                        let current = lines[index].trimmingCharacters(in: .whitespaces)
                        if current.hasPrefix(fence), current.allSatisfy({ $0 == fenceCharacter }) { index += 1; break }
                        code.append(Converter.dedent(lines[index], by: fenceIndent))
                        index += 1
                    }
                    html += "<pre><code>" + Converter.escape(code.joined(separator: "\n")) + "</code></pre>"
                    continue
                }
                // 缩进代码块（不打断段落）
                if paragraph.isEmpty, Converter.indent(of: line) >= 4 {
                    var code: [String] = []
                    while index < lines.count {
                        let current = lines[index]
                        if current.trimmingCharacters(in: .whitespaces).isEmpty {
                            code.append("")
                        } else if Converter.indent(of: current) >= 4 {
                            code.append(Converter.dedent(current, by: 4))
                        } else { break }
                        index += 1
                    }
                    while code.last?.isEmpty == true { code.removeLast() }
                    html += "<pre><code>" + Converter.escape(code.joined(separator: "\n")) + "</code></pre>"
                    continue
                }
                // 段落里的 === / --- 下划线：段落变标题（三级以下的情况由切章处理一、二级，这里兜底）
                if !paragraph.isEmpty, let level = Converter.setextLevel(line), paragraph.count >= 1 {
                    let text = paragraph.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
                    paragraph = []
                    html += "<h\(level)>\(inline(text))</h\(level)>"
                    index += 1
                    continue
                }
                if let heading = Converter.atxHeading(line) {
                    closeParagraph(&html, &self)
                    // 章节内的一、二级标题已经切成章；这里出现的是三级及以下。
                    html += "<h\(heading.level)>\(inline(heading.text))</h\(heading.level)>"
                    index += 1
                    continue
                }
                if Converter.isRule(line) {
                    closeParagraph(&html, &self)
                    html += "<hr/>"
                    index += 1
                    continue
                }
                // 引用
                if Converter.indent(of: line) < 4, trimmed.hasPrefix(">") {
                    closeParagraph(&html, &self)
                    var quoted: [String] = []
                    while index < lines.count {
                        let current = lines[index].trimmingCharacters(in: .whitespaces)
                        if current.hasPrefix(">") {
                            var content = String(current.dropFirst())
                            if content.hasPrefix(" ") { content.removeFirst() }
                            quoted.append(content)
                        } else if !current.isEmpty, !(quoted.last ?? "").trimmingCharacters(in: .whitespaces).isEmpty,
                                  Converter.listMarker(lines[index]) == nil, !Converter.isRule(lines[index]) {
                            quoted.append(current) // 懒惰续行
                        } else { break }
                        index += 1
                    }
                    html += "<blockquote>" + blocks(quoted) + "</blockquote>"
                    continue
                }
                // 列表
                if let marker = Converter.listMarker(line), Converter.indent(of: line) < 4,
                   paragraph.isEmpty || !trimmed.isEmpty {
                    // 段落中间出现的有序数字（如「2019. 年」）不打断段落，除非从 1 开始
                    if !paragraph.isEmpty, marker.ordered, marker.start != 1 {
                        paragraph.append(line)
                        index += 1
                        continue
                    }
                    closeParagraph(&html, &self)
                    html += list(lines, from: &index, first: marker)
                    continue
                }
                // 表格
                if paragraph.isEmpty, trimmed.contains("|"), index + 1 < lines.count,
                   Converter.isTableSeparator(lines[index + 1]) {
                    let header = Converter.tableCells(trimmed)
                    let aligns = Converter.tableCells(lines[index + 1]).map { cell -> String in
                        let value = cell.trimmingCharacters(in: .whitespaces)
                        if value.hasPrefix(":"), value.hasSuffix(":") { return " style=\"text-align:center\"" }
                        if value.hasSuffix(":") { return " style=\"text-align:right\"" }
                        return ""
                    }
                    func align(_ column: Int) -> String { column < aligns.count ? aligns[column] : "" }
                    var table = "<table><thead><tr>"
                    for (column, cell) in header.enumerated() { table += "<th\(align(column))>\(inline(cell))</th>" }
                    table += "</tr></thead><tbody>"
                    index += 2
                    while index < lines.count {
                        let row = lines[index].trimmingCharacters(in: .whitespaces)
                        guard !row.isEmpty, row.contains("|") else { break }
                        table += "<tr>"
                        for (column, cell) in Converter.tableCells(row).enumerated() {
                            table += "<td\(align(column))>\(inline(cell))</td>"
                        }
                        table += "</tr>"
                        index += 1
                    }
                    html += table + "</tbody></table>"
                    continue
                }
                paragraph.append(line)
                index += 1
            }
            closeParagraph(&html, &self)
            return html
        }

        /// 一个列表（同一缩进、同一种标记的连续项），项内内容递归按块解析，所以能嵌套。
        mutating func list(_ lines: [String], from index: inout Int,
                           first: ListMarker) -> String {
            var items: [[String]] = []
            var loose = false
            while index < lines.count {
                let line = lines[index]
                guard let marker = Converter.listMarker(line), marker.ordered == first.ordered,
                      Converter.indent(of: line) < first.contentIndent, !Converter.isRule(line) else { break }
                var item = [marker.content]
                index += 1
                var sawBlank = false
                while index < lines.count {
                    let current = lines[index]
                    if current.trimmingCharacters(in: .whitespaces).isEmpty {
                        sawBlank = true
                        item.append("")
                        index += 1
                        continue
                    }
                    if Converter.indent(of: current) >= marker.contentIndent {
                        item.append(Converter.dedent(current, by: marker.contentIndent))
                        index += 1
                        continue
                    }
                    if !sawBlank, Converter.listMarker(current) == nil, !Converter.isRule(current),
                       Converter.atxHeading(current) == nil,
                       !current.trimmingCharacters(in: .whitespaces).hasPrefix(">"),
                       !current.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        item.append(current.trimmingCharacters(in: .whitespaces)) // 懒惰续行
                        index += 1
                        continue
                    }
                    break
                }
                while item.last?.isEmpty == true { item.removeLast() }
                if sawBlank, index < lines.count, Converter.listMarker(lines[index]) != nil { loose = true }
                if item.dropFirst().contains(where: { $0.isEmpty }) { loose = true }
                items.append(item)
                if sawBlank, index < lines.count, Converter.listMarker(lines[index]) == nil { break }
            }
            let tag = first.ordered ? "ol" : "ul"
            var html = first.ordered && first.start != 1 ? "<ol start=\"\(first.start)\">" : "<\(tag)>"
            for item in items {
                var content = blocks(item)
                if !loose, content.hasPrefix("<p>"), let close = content.range(of: "</p>") {
                    // 紧凑列表：第一段不包 <p>
                    content = String(content[content.index(content.startIndex, offsetBy: 3)..<close.lowerBound])
                        + String(content[close.upperBound...])
                }
                html += "<li>" + content + "</li>"
            }
            return html + "</\(tag)>"
        }

        // MARK: Inline

        static func escape(_ text: String) -> String { MOBIMarkupNormalizer.escaped(text) }

        /// 章名去掉 Markdown 标记。
        static func plainTitle(_ text: String) -> String {
            var value = text
            value = value.replacingOccurrences(of: #"!\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            value = value.replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            value = value.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            value = value.replacingOccurrences(of: #"\\([\\`*_{}\[\]()#+\-.!|~])"#, with: "$1", options: .regularExpression)
            value = value.replacingOccurrences(of: #"[*_`~]{1,3}"#, with: "", options: .regularExpression)
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? text : trimmed
        }

        /// 行内标记 → HTML。代码、链接、图片、HTML 标签先换成占位符，剩下的转义后再处理强调。
        mutating func inline(_ text: String) -> String {
            var tokens: [String] = []
            func token(_ html: String) -> String {
                tokens.append(html)
                return "\u{E000}\(tokens.count - 1)\u{E001}"
            }
            var source = text
            // 行内代码（里面的反斜杠、星号等原样保留）
            source = Converter.replace(#"(`+)(.+?)\1"#, in: source) { groups in
                token("<code>" + Converter.escape(groups[2].trimmingCharacters(in: .whitespaces)) + "</code>")
            }
            // 反斜杠转义
            source = Converter.replace(#"\\([\\`*_{}\[\]()#+\-.!|~<>])"#, in: source) { groups in
                token(Converter.escape(groups[1]))
            }
            // 图片
            source = Converter.replace(#"!\[([^\]]*)\]\(\s*<?([^)\s>]*)>?(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)"#, in: source) { groups in
                let alt = groups[1]
                if let href = self.embedImage(groups[2]) {
                    return token("<img src=\"\(Converter.escape("../" + href))\" alt=\"\(Converter.escape(alt))\"/>")
                }
                return token(Converter.escape(alt))
            }
            // 链接
            source = Converter.replace(#"\[((?:[^\[\]]|\[[^\]]*\])*)\]\(\s*<?([^)\s>]*)>?(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)"#, in: source) { groups in
                let label = groups[1]
                let url = groups[2]
                let open = token(Converter.isExternal(url) ? "<a href=\"\(Converter.escape(url))\">" : "<span>")
                let close = token(Converter.isExternal(url) ? "</a>" : "</span>")
                return open + label + close
            }
            // 自动链接
            source = Converter.replace(#"<((?:https?|mailto):[^\s<>]+)>"#, in: source) { groups in
                token("<a href=\"\(Converter.escape(groups[1]))\">\(Converter.escape(groups[1]))</a>")
            }
            // 原样的 HTML 标签（交给 SwiftSoup 整理成 XHTML）
            source = Converter.replace(#"</?[A-Za-z][A-Za-z0-9-]*(?:\s[^<>]*)?/?>"#, in: source) { groups in
                token(groups[0])
            }
            var html = Converter.escape(source)
            html = html.replacingOccurrences(of: #"\*\*(?=\S)(.+?)(?<=\S)\*\*"#, with: "<strong>$1</strong>", options: .regularExpression)
            html = html.replacingOccurrences(of: #"(?<![\p{L}\p{N}_])__(?=\S)(.+?)(?<=\S)__(?![\p{L}\p{N}_])"#, with: "<strong>$1</strong>", options: .regularExpression)
            html = html.replacingOccurrences(of: #"~~(?=\S)(.+?)(?<=\S)~~"#, with: "<del>$1</del>", options: .regularExpression)
            html = html.replacingOccurrences(of: #"\*(?=[^\s*])(.+?)(?<=[^\s*])\*"#, with: "<em>$1</em>", options: .regularExpression)
            html = html.replacingOccurrences(of: #"(?<![\p{L}\p{N}_])_(?=[^\s_])(.+?)(?<=[^\s_])_(?![\p{L}\p{N}_])"#, with: "<em>$1</em>", options: .regularExpression)
            // 占位符换回（可能嵌套，多换几轮）
            for _ in 0..<4 where html.contains("\u{E000}") {
                html = Converter.replace("\u{E000}(\\d+)\u{E001}", in: html) { groups in
                    Int(groups[1]).flatMap { tokens.indices.contains($0) ? tokens[$0] : nil } ?? ""
                }
            }
            return html
        }

        static func isExternal(_ url: String) -> Bool {
            let lower = url.lowercased()
            return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:")
        }

        static func replace(_ pattern: String, in text: String, _ transform: ([String]) -> String) -> String {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
            let source = text as NSString
            var result = ""
            var cursor = 0
            for match in expression.matches(in: text, range: NSRange(location: 0, length: source.length)) {
                result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                let groups = (0..<match.numberOfRanges).map { index -> String in
                    let range = match.range(at: index)
                    return range.location == NSNotFound ? "" : source.substring(with: range)
                }
                result += transform(groups)
                cursor = match.range.location + match.range.length
            }
            result += source.substring(from: cursor)
            return result
        }

        /// data: 图片和 Markdown 文件旁边的本地图片收进书里；网络图片返回 nil（丢掉）。
        mutating func embedImage(_ reference: String) -> String? {
            if let existing = imageByKey[reference] { return existing }
            var loaded: Data?
            if reference.lowercased().hasPrefix("data:image/"), let comma = reference.firstIndex(of: ",") {
                let header = reference[..<comma].lowercased()
                let payload = String(reference[reference.index(after: comma)...])
                loaded = header.contains(";base64") ? Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
                    : payload.removingPercentEncoding.map { Data($0.utf8) }
            } else if !reference.isEmpty, !reference.contains(":"), !reference.hasPrefix("/") {
                let path = reference.removingPercentEncoding ?? reference
                let url = baseDirectory.appendingPathComponent(path).standardizedFileURL
                // 只读文件旁边（同一文件夹或子文件夹）的图片。
                if url.path.hasPrefix(baseDirectory.standardizedFileURL.path + "/") {
                    loaded = try? Data(contentsOf: url, options: .mappedIfSafe)
                }
            }
            guard let data = loaded, data.count < 20_000_000 else { return nil }
            let type: (mediaType: String, extension: String)
            if let known = MOBIConvertedBook.Resource.imageType(of: data) {
                type = known
            } else if data.prefix(4) == Data("RIFF".utf8), data.count > 12, data.subdata(in: 8..<12) == Data("WEBP".utf8) {
                type = ("image/webp", "webp")
            } else if let text = String(data: data.prefix(512), encoding: .utf8), text.contains("<svg") {
                type = ("image/svg+xml", "svg")
            } else {
                return nil
            }
            let href = String(format: "images/image%04d.%@", images.count + 1, type.extension)
            images.append(Image(href: href, mediaType: type.mediaType, data: data))
            imageByKey[reference] = href
            return href
        }

        /// 拼出来的 HTML 交给 SwiftSoup 整理成合法的 XHTML（自闭合标签、未闭合的标签、实体）。
        static func xhtml(_ html: String) -> String {
            do {
                let document = try SwiftSoup.parseBodyFragment(html)
                document.outputSettings().syntax(syntax: .xml).escapeMode(.xhtml).prettyPrint(pretty: false)
                // 脚本、样式、表单等不进书
                for element in try document.select("script, style, iframe, object, embed, form, input, button").array() {
                    try element.remove()
                }
                return try document.body()?.html() ?? escape(html)
            } catch {
                return "<p>" + escape(html) + "</p>"
            }
        }
    }
}

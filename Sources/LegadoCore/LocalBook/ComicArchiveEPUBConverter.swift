// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Page selection and ordering adapted from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Core/Comic/LocalMangaArchive.swift (`isImageEntryPath`, natural sort of entry paths, ComicInfo.xml);
// adapted for 墨卷 (Legado iOS). See THIRD_PARTY_NOTICES.md.

import CoreFoundation
import Foundation
import ZIPFoundation

/// CBZ 漫画和装着图片的 ZIP 漫画包：导入时转成每页一张图的 EPUB 3，之后和真正的 EPUB 走同一条导入、阅读路径
/// （原生 EPUB 引擎把「只有一张图、没有文字」的页面整页显示）。
///
/// · 页面：jpg / jpeg / png / gif / webp，按完整路径自然排序（「2.jpg」在「10.jpg」前面）；
///   跳过 `__MACOSX`、隐藏文件和隐藏文件夹。
/// · 第一张图做封面。
/// · 图片分在两个以上文件夹里时，每个文件夹是一章（目录里一项，指向它的第一页）。
/// · `ComicInfo.xml` 里有 Series / Title、Writer 时作为书名、作者。
enum ComicArchiveEPUBConverter {
    enum ConversionError: Error, LocalizedError, Sendable, Equatable {
        case unreadableArchive
        case noImages

        var errorDescription: String? {
            switch self {
            case .unreadableArchive: "无法读取这个压缩包，文件可能已损坏或加了密码"
            case .noImages: "这个 ZIP 里没有可读的图片"
            }
        }
    }

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp"]

    /// 单张图片的上限（和 EPUB 读取一侧的单个资源上限一致）。
    private static let imageLimit: UInt64 = 32 * 1_024 * 1_024

    struct Page {
        /// 压缩包里的条目（读数据用）。
        var entry: Entry
        /// 解码后的路径（排序、分章用）。
        var path: String
    }

    struct Chapter {
        var title: String
        /// 这一章第一页在全部页面里的下标。
        var firstPage: Int
    }

    // MARK: Archive

    /// 条目路径：标了 UTF-8 的照用；没标的先按 UTF-8 解，解不出再按 GB18030（Windows 中文系统打的包），最后用 CP437。
    static func decodedPath(_ entry: Entry) -> String {
        let utf8 = entry.path(using: .utf8)
        if !utf8.isEmpty { return utf8 }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let chinese = entry.path(using: gb18030)
        return chinese.isEmpty ? entry.path : chinese
    }

    /// 是不是漫画页：图片扩展名，不在 `__MACOSX` 或任何隐藏文件夹里，本身也不是隐藏文件（`._xxx.jpg` 等）。
    static func isImagePath(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let name = components.last, !name.hasPrefix(".") else { return false }
        guard !components.contains(where: { $0.hasPrefix(".") || $0 == "__MACOSX" }) else { return false }
        return imageExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// 压缩包里的全部漫画页，按路径自然排序。
    static func pages(in archive: Archive) -> [Page] {
        var seen = Set<String>()
        var result: [Page] = []
        for entry in archive where entry.type == .file {
            let path = decodedPath(entry).replacingOccurrences(of: "\\", with: "/")
            guard isImagePath(path), seen.insert(path).inserted else { continue }
            result.append(Page(entry: entry, path: path))
        }
        result.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return result
    }

    /// 压缩包里有没有漫画页（不是 ZIP、打不开时也返回 false）。
    static func containsImages(_ url: URL) -> Bool {
        guard let archive = try? Archive(url: url, accessMode: .read) else { return false }
        for entry in archive where entry.type == .file {
            if isImagePath(decodedPath(entry).replacingOccurrences(of: "\\", with: "/")) { return true }
        }
        return false
    }

    /// 压缩包其实是一本 EPUB（有 `mimetype` = application/epub+zip）。
    static func isEPUBContainer(_ url: URL) -> Bool {
        guard let archive = try? Archive(url: url, accessMode: .read), let entry = archive["mimetype"],
              entry.uncompressedSize < 256 else { return false }
        var data = Data()
        guard (try? archive.extract(entry) { data.append($0) }) != nil else { return false }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "application/epub+zip"
    }

    /// 分章：图片分在两个以上文件夹里时，每个文件夹一章，章名是文件夹路径（去掉所有页面共同的上层文件夹）。
    static func chapters(for pages: [Page]) -> [Chapter] {
        let folders = pages.map { ($0.path as NSString).deletingLastPathComponent }
        var order: [String] = []
        var firstPage: [String: Int] = [:]
        for (index, folder) in folders.enumerated() where firstPage[folder] == nil {
            firstPage[folder] = index
            order.append(folder)
        }
        guard order.count > 1 else { return [] }
        let common = commonFolder(order)
        return order.map { folder in
            var title = folder
            if !common.isEmpty, title.hasPrefix(common + "/") { title = String(title.dropFirst(common.count + 1)) }
            title = title.replacingOccurrences(of: "/", with: " / ")
            if title.isEmpty { title = "未分章" }
            return Chapter(title: title, firstPage: firstPage[folder] ?? 0)
        }
    }

    private static func commonFolder(_ folders: [String]) -> String {
        guard var prefix = folders.first?.split(separator: "/").map(String.init) else { return "" }
        for folder in folders.dropFirst() {
            let parts = folder.split(separator: "/").map(String.init)
            var count = 0
            while count < prefix.count, count < parts.count, prefix[count] == parts[count] { count += 1 }
            prefix = Array(prefix.prefix(count))
        }
        return prefix.joined(separator: "/")
    }

    // MARK: Conversion

    /// 把 `source`（.cbz / .zip）转成 EPUB 写到 `destination`。`fallbackTitle` 是没有 ComicInfo 书名时用的书名（原文件名）。
    static func convert(source: URL, to destination: URL, fallbackTitle: String) throws {
        let archive: Archive
        do { archive = try Archive(url: source, accessMode: .read) }
        catch { throw ConversionError.unreadableArchive }
        let allPages = pages(in: archive)
        guard !allPages.isEmpty else { throw ConversionError.noImages }

        let info = comicInfo(in: archive)
        let title = firstNonEmpty(info["Series"], info["Title"], fallbackTitle)
        let author = firstNonEmpty(info["Writer"], info["Penciller"])

        // 图片先解到临时文件夹（不把整本漫画放进内存），打包时一张张读。
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("ComicEPUB-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        var images: [(href: String, mediaType: String, file: URL)] = []
        var keptPages: [Page] = []
        var fingerprint = "\(allPages.count)"
        for page in allPages {
            guard page.entry.uncompressedSize <= imageLimit else { continue }
            var data = Data()
            do {
                _ = try archive.extract(page.entry) { data.append($0) }
            } catch {
                continue
            }
            guard let type = imageType(data: data, path: page.path) else { continue }
            let number = images.count + 1
            let name = String(format: "p%04d.", number) + type.extension
            let file = staging.appendingPathComponent(name)
            try data.write(to: file)
            images.append((href: "images/" + name, mediaType: type.mediaType, file: file))
            keptPages.append(page)
            fingerprint += "|" + page.path + ":\(page.entry.checksum)"
        }
        guard !images.isEmpty else { throw ConversionError.noImages }
        // 读不出的图片跳过了，章节按实际写进去的页来分。
        let chapterList = chapters(for: keptPages)

        try write(images: images, chapters: chapterList, title: title, author: author,
                  identifier: "urn:sha256:" + EPUBPackageArchive.sha256(Data(fingerprint.utf8)), to: destination)
    }

    /// 图片格式：先看文件头，认不出再按扩展名。
    static func imageType(data: Data, path: String) -> (mediaType: String, extension: String)? {
        guard !data.isEmpty else { return nil }
        if let known = MOBIConvertedBook.Resource.imageType(of: data), known.extension != "bmp" { return known }
        if data.count > 12, data.prefix(4) == Data("RIFF".utf8), data.subdata(in: 8..<12) == Data("WEBP".utf8) {
            return ("image/webp", "webp")
        }
        switch (path as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": return ("image/jpeg", "jpg")
        case "png": return ("image/png", "png")
        case "gif": return ("image/gif", "gif")
        case "webp": return ("image/webp", "webp")
        default: return nil
        }
    }

    /// `ComicInfo.xml`（ComicRack 格式）里的简单字段。
    private static func comicInfo(in archive: Archive) -> [String: String] {
        var infoEntry: Entry?
        for entry in archive where entry.type == .file {
            let path = decodedPath(entry)
            guard !path.contains("__MACOSX"), path.lowercased().hasSuffix("comicinfo.xml") else { continue }
            if infoEntry == nil || path.count < decodedPath(infoEntry!).count { infoEntry = entry }
        }
        guard let entry = infoEntry, entry.uncompressedSize < 1_000_000 else { return [:] }
        var data = Data()
        guard (try? archive.extract(entry) { data.append($0) }) != nil,
              let xml = String(data: data, encoding: .utf8) else { return [:] }
        var values: [String: String] = [:]
        for key in ["Series", "Title", "Writer", "Penciller"] {
            guard let expression = try? NSRegularExpression(pattern: "<\(key)>([\\s\\S]*?)</\(key)>") else { continue }
            let range = NSRange(location: 0, length: (xml as NSString).length)
            guard let match = expression.firstMatch(in: xml, range: range), match.numberOfRanges > 1 else { continue }
            let raw = (xml as NSString).substring(with: match.range(at: 1))
            let value = unescapeXML(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { values[key] = value }
        }
        return values
    }

    private static func unescapeXML(_ text: String) -> String {
        var result = text
        let pairs: [(String, String)] = [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")]
        for (entity, character) in pairs {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result
    }

    private static func firstNonEmpty(_ values: String?...) -> String {
        for value in values {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    // MARK: Package

    /// 图片页样式：没有边距，图片等比缩放到页面内。
    static let stylesheet = """
        @page { margin: 0; }
        html, body { margin: 0; padding: 0; width: 100%; height: 100%; }
        body { text-align: center; }
        div.page { margin: 0; padding: 0; width: 100%; height: 100vh; text-align: center; }
        div.page img { display: block; margin: 0 auto; width: auto; height: auto; max-width: 100%; max-height: 100vh; object-fit: contain; }

        """

    private static func pageDocument(title: String, image: String, lang: String) -> String {
        let escape = MOBIMarkupNormalizer.escaped
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="\(escape(lang))" lang="\(escape(lang))">
            <head><meta charset="UTF-8"/><title>\(escape(title))</title><link rel="stylesheet" type="text/css" href="../style/comic.css"/></head>
            <body><div class="page"><img src="../\(escape(image))" alt=""/></div></body>
            </html>

            """
    }

    private static func write(images: [(href: String, mediaType: String, file: URL)], chapters: [Chapter],
                              title: String, author: String, identifier: String, to url: URL) throws {
        let escape = MOBIMarkupNormalizer.escaped
        let lang = title.unicodeScalars.contains { $0.value >= 0x3040 && $0.value <= 0x9FFF } ? "zh" : "und"
        var entries: [EPUBPackageArchive.Entry] = []
        var manifest = """
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="css" href="style/comic.css" media-type="text/css"/>

            """
        var spine = ""
        // 每页的标题：分章时是「章名 · 第 n 页」（每章第一页就是章名），不分章时是「第 n 页」。
        var chapterStarts: [Int: Chapter] = [:]
        for chapter in chapters { chapterStarts[chapter.firstPage] = chapter }
        var currentChapter: Chapter?
        for (index, image) in images.enumerated() {
            if let start = chapterStarts[index] { currentChapter = start }
            let pageTitle: String
            if let chapter = currentChapter {
                let number = index - chapter.firstPage + 1
                pageTitle = number == 1 ? chapter.title : "\(chapter.title) · 第 \(number) 页"
            } else {
                pageTitle = "第 \(index + 1) 页"
            }
            let id = String(format: "p%04d", index + 1)
            let href = "pages/\(id).xhtml"
            entries.append(.text("OPS/" + href, pageDocument(title: pageTitle, image: image.href, lang: lang)))
            let imageID = String(format: "img%04d", index + 1)
            let properties = index == 0 ? " properties=\"cover-image\"" : ""
            manifest += "    <item id=\"\(id)\" href=\"\(href)\" media-type=\"application/xhtml+xml\"/>\n"
            manifest += "    <item id=\"\(imageID)\" href=\"\(escape(image.href))\" media-type=\"\(image.mediaType)\"\(properties)/>\n"
            spine += "    <itemref idref=\"\(id)\"/>\n"
            entries.append(EPUBPackageArchive.Entry(path: "OPS/" + image.href, content: .file(image.file), compressed: false))
        }

        // 目录：分章时每章一项；不分章时只有一项（书名，指向第一页）。
        var navItems = ""
        if chapters.isEmpty {
            navItems = "<li><a href=\"pages/p0001.xhtml\">\(escape(title))</a></li>"
        } else {
            for chapter in chapters {
                let href = String(format: "pages/p%04d.xhtml", chapter.firstPage + 1)
                navItems += "<li><a href=\"\(href)\">\(escape(chapter.title))</a></li>"
            }
        }
        entries.append(.text("OPS/nav.xhtml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="\(escape(lang))" lang="\(escape(lang))">
            <head><title>\(escape(title))</title></head>
            <body><nav epub:type="toc" id="toc"><ol>\(navItems)</ol></nav></body>
            </html>

            """))
        entries.append(.text("OPS/style/comic.css", stylesheet))
        let creator = author.isEmpty ? "" : "    <dc:creator id=\"creator1\">\(escape(author))</dc:creator>\n"
        entries.append(.text("OPS/package.opf", """
            <?xml version="1.0" encoding="UTF-8"?>
            <package version="3.0" unique-identifier="bookid" xmlns="http://www.idpf.org/2007/opf" xml:lang="\(escape(lang))">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="bookid">\(escape(identifier))</dc:identifier>
                <dc:title>\(escape(title))</dc:title>
                <dc:language>\(escape(lang))</dc:language>
            \(creator)    <meta name="cover" content="img0001"/>
                <meta property="dcterms:modified">\(EPUBPackageArchive.modifiedTimestamp())</meta>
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
}

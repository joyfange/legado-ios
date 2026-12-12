import Foundation
import Testing
import ZIPFoundation
@testable import LegadoCore

struct ComicAndHTMLConversionTests {
    /// 1×1 的 PNG。
    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeZip(at url: URL, files: [(String, Data)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in files {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
    }

    private func entryText(_ path: String, in url: URL) throws -> String {
        let archive = try Archive(url: url, accessMode: .read)
        let entry = try #require(archive[path])
        var data = Data()
        _ = try archive.extract(entry) { data.append($0) }
        return String(decoding: data, as: UTF8.self)
    }

    @Test func comicPagesAreNaturallySortedAndFiltered() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("测试漫画.cbz")
        try makeZip(at: source, files: [
            ("漫画/第2话/10.png", Self.png),
            ("漫画/第2话/2.png", Self.png),
            ("漫画/第1话/1.png", Self.png),
            ("__MACOSX/漫画/第1话/._1.png", Data([0, 1, 2])),
            ("漫画/.hidden.png", Self.png),
            ("漫画/说明.txt", Data("不是图片".utf8))
        ])
        let archive = try Archive(url: source, accessMode: .read)
        let pages = ComicArchiveEPUBConverter.pages(in: archive)
        #expect(pages.map(\.path) == ["漫画/第1话/1.png", "漫画/第2话/2.png", "漫画/第2话/10.png"])
        #expect(ComicArchiveEPUBConverter.chapters(for: pages).map(\.title) == ["第1话", "第2话"])
        #expect(ComicArchiveEPUBConverter.chapters(for: pages).map(\.firstPage) == [0, 1])
    }

    @Test func comicArchiveBecomesImagePageEPUB() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("测试漫画.zip")
        try makeZip(at: source, files: [("b/2.png", Self.png), ("a/1.png", Self.png), ("a/3.png", Self.png)])
        #expect(LocalBookConversion.containsComicImages(source))

        let target = directory.appendingPathComponent("out.epub")
        try LocalBookConversion.convertToEPUB(source: source, destination: target, fallbackTitle: "测试漫画")
        let opf = try entryText("OPS/package.opf", in: target)
        #expect(opf.contains("<dc:title>测试漫画</dc:title>"))
        #expect(opf.contains("properties=\"cover-image\""))
        #expect(opf.components(separatedBy: "<itemref ").count - 1 == 3)
        let page = try entryText("OPS/pages/p0001.xhtml", in: target)
        #expect(page.contains("<img src=\"../images/p0001.png\""))
        let nav = try entryText("OPS/nav.xhtml", in: target)
        #expect(nav.contains(">a<") && nav.contains(">b<"))

        let library = directory.appendingPathComponent("Library", isDirectory: true)
        let stored = try LocalBookService().importFile(at: source, into: library)
        #expect(stored.book.name == "测试漫画")
        #expect(URL(string: stored.book.bookUrl)?.pathExtension == "epub")
        #expect(stored.chapters.count == 3)
    }

    @Test func zipWithoutImagesIsRefused() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("资料.zip")
        try makeZip(at: source, files: [("readme.txt", Data("hello".utf8)), ("__MACOSX/._a.jpg", Data([1]))])
        #expect(!LocalBookConversion.containsComicImages(source))
        let target = directory.appendingPathComponent("out.epub")
        #expect(throws: ComicArchiveEPUBConverter.ConversionError.noImages) {
            try LocalBookConversion.convertToEPUB(source: source, destination: target, fallbackTitle: "资料")
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(ComicArchiveEPUBConverter.ConversionError.noImages.localizedDescription == "这个 ZIP 里没有可读的图片")
    }

    @Test func htmlSplitsByHeadingsAndReadsDeclaredCharset() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("网页.html")
        let html = """
            <html lang="zh-CN"><head><meta http-equiv="Content-Type" content="text/html; charset=gb2312">
            <title>网页小说</title><meta name="author" content="作者乙"><style>p { color: red; }</style>
            <script>alert("脚本内容")</script></head>
            <body><p>序言文字</p>
            <div class="content"><h1>第一卷</h1><p>卷首<b>加粗</b></p>
            <h2>第一章</h2><p onclick="x()">第一章正文</p><a href="#top">回到顶部</a>
            <h2>第二章</h2><ul><li>列表项</li></ul></div>
            <script>document.write("另一段脚本")</script></body></html>
            """
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        try #require(html.data(using: gb18030)).write(to: source)

        let library = directory.appendingPathComponent("Library", isDirectory: true)
        let stored = try LocalBookService().importFile(at: source, into: library)
        #expect(stored.book.name == "网页小说")
        #expect(stored.book.author == "作者乙")
        let titles = stored.chapters.map(\.title)
        #expect(titles.contains("第一卷") && titles.contains("第一章") && titles.contains("第二章"))
        let first = try #require(stored.chapters.first { $0.title == "第一章" })
        let content = try LocalBookService().loadContent(book: stored.book, chapter: first)
        #expect(content.content.contains("第一章正文"))
        #expect(!content.content.contains("脚本"))
        let intro = try #require(stored.chapters.first)
        let introContent = try LocalBookService().loadContent(book: stored.book, chapter: intro)
        #expect(introContent.content.contains("序言文字"))
    }

    @Test func htmlWithoutHeadingsIsOneChapter() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("短文.htm")
        try "<p>只有一段文字。</p><p>第二段。</p>".write(to: source, atomically: true, encoding: .utf8)
        let target = directory.appendingPathComponent("out.epub")
        try LocalBookConversion.convertToEPUB(source: source, destination: target, fallbackTitle: "短文")
        let report = try LocalBookService().openFile(at: target)
        #expect(report.book.name == "短文")
        #expect(report.chapters.count == 1)
        #expect(HTMLEPUBConverter.declaredCharset(Data("<meta charset=\"GBK\">".utf8))?.lowercased() == "gbk")
        #expect(HTMLEPUBConverter.encoding(named: "gb2312") == HTMLEPUBConverter.gb18030)
    }
}

import CoreGraphics
import Foundation
@preconcurrency import PDFKit
import Testing
import ZIPFoundation
@testable import LegadoCore

/// CBZ / ZIP 漫画和 PDF：原样存进书库，用固定页阅读器读；书架记录按页计进度。
struct FixedPageBookTests {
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

    /// 几页白纸的 PDF；`password` 不为空时加密码。
    private func makePDF(at url: URL, pages: Int, title: String? = nil, author: String? = nil, password: String? = nil) throws {
        var info: [CFString: Any] = [:]
        if let title { info[kCGPDFContextTitle] = title }
        if let author { info[kCGPDFContextAuthor] = author }
        if let password {
            info[kCGPDFContextUserPassword] = password
            info[kCGPDFContextOwnerPassword] = password
        }
        var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, info as CFDictionary))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 20, y: 20, width: 50, height: 50))
            context.endPDFPage()
        }
        context.closePDF()
    }

    @Test func comicArchiveIsStoredAsIsWithPageProgress() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("测试漫画.cbz")
        try makeZip(at: source, files: [
            ("漫画/第2话/10.png", Self.png),
            ("漫画/第2话/2.png", Self.png),
            ("漫画/第1话/1.png", Self.png)
        ])
        #expect(LocalBookService.canImport(source))
        #expect(LocalBookService.importableExtensions.isSuperset(of: ["cbz", "zip", "pdf"]))

        let library = directory.appendingPathComponent("Library", isDirectory: true)
        let stored = try LocalBookService().importFile(at: source, into: library)
        let storedURL = try #require(URL(string: stored.book.bookUrl))
        #expect(storedURL.pathExtension == "cbz")
        #expect(FileManager.default.contentsEqual(atPath: storedURL.path, andPath: source.path))
        #expect(LocalFixedPageBook.isFixedPage(stored.book))
        #expect(stored.book.name == "测试漫画")
        #expect(stored.book.totalChapterNum == 3)
        #expect(stored.book.coverUrl?.hasPrefix("data:image/png;base64,") == true)
        #expect(stored.chapters.map(\.title) == ["第1话", "第2话", "第2话 · 第 2 页"])

        // 书库里的文件名是 UUID（LocalBookService.importFile），重新打开时书名来自文件名；页数、目录照旧。
        let reopened = try LocalBookService().openFile(at: storedURL)
        #expect(reopened.book.totalChapterNum == 3)
        #expect(reopened.chapters.map(\.title) == stored.chapters.map(\.title))
        let chapters = try LocalBookService().loadChapters(book: stored.book).chapters
        #expect(chapters.count == 3)
        #expect(try LocalBookService().loadCover(at: storedURL) != nil)
    }

    @Test func comicInfoProvidesTitleAuthorAndSummary() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("vol01.zip")
        let xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <ComicInfo><Title>第一卷</Title><Series>海边的故事</Series><Writer>作者甲</Writer>
            <Summary>简介文字</Summary><Manga>YesAndRightToLeft</Manga></ComicInfo>
            """
        try makeZip(at: source, files: [("ComicInfo.xml", Data(xml.utf8)), ("001.jpg", Self.png), ("002.webp", Self.png)])
        let info = try LocalMangaArchive.inspect(url: source)
        #expect(info.title == "海边的故事")
        #expect(info.author == "作者甲")
        #expect(info.summary == "简介文字")
        #expect(info.pageCount == 2)
        #expect(info.chapters.isEmpty)
        #expect(info.comicInfo?.manga == "YesAndRightToLeft")
        #expect(LocalFixedPageBook.pageTitle(page: 1, kind: .comic, sections: info.chapters) == "第 2 页")
    }

    @Test func archiveReaderReadsSinglePages() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("书.cbz")
        try makeZip(at: source, files: [("b/1.png", Self.png), ("a/1.png", Self.png), ("a/readme.txt", Data("x".utf8))])
        let reader = LocalMangaArchiveReader()
        let paths = try await reader.imageEntryPaths(in: source)
        #expect(paths == ["a/1.png", "b/1.png"])
        let data = try await reader.data(entryPath: "b/1.png", in: source)
        #expect(data == Self.png)
        let size = try await reader.imagePixelSize(entryPath: "a/1.png", in: source)
        #expect(size == CGSize(width: 1, height: 1))
        let chapters = try await reader.chapters(in: source)
        #expect(chapters == [LocalFixedPageSection(title: "a", startPage: 0), LocalFixedPageSection(title: "b", startPage: 1)])
        await reader.close()
    }

    @Test func pdfIsStoredAsIsWithBookmarks() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = directory.appendingPathComponent("raw.pdf")
        try makePDF(at: raw, pages: 4, title: "Microsoft Word - 文档1", author: "作者乙")
        // 加两个书签：第一章 → 第 1 页，第二章 → 第 3 页（第二章下面一个小节 → 第 4 页）。
        let document = try #require(PDFDocument(url: raw))
        let root = PDFOutline()
        let first = PDFOutline()
        first.label = "第一章"
        first.destination = PDFDestination(page: try #require(document.page(at: 0)), at: .zero)
        let second = PDFOutline()
        second.label = "第二章"
        second.destination = PDFDestination(page: try #require(document.page(at: 2)), at: .zero)
        let child = PDFOutline()
        child.label = "小节"
        child.destination = PDFDestination(page: try #require(document.page(at: 3)), at: .zero)
        root.insertChild(first, at: 0)
        root.insertChild(second, at: 1)
        second.insertChild(child, at: 0)
        document.outlineRoot = root
        let source = directory.appendingPathComponent("我的讲义.pdf")
        #expect(document.write(to: source))

        let info = try LocalPDFArchive.inspect(url: source)
        #expect(info.title == "我的讲义")
        #expect(info.author == "作者乙")
        #expect(info.pageCount == 4)
        #expect(info.sections.map(\.startPage) == [0, 2, 3])
        #expect(info.sections.map { $0.title.trimmingCharacters(in: .whitespaces) } == ["第一章", "第二章", "小节"])
        #expect(info.sections[2].title.hasPrefix("\u{2007}"))

        let library = directory.appendingPathComponent("Library", isDirectory: true)
        let stored = try LocalBookService().importFile(at: source, into: library)
        #expect(URL(string: stored.book.bookUrl)?.pathExtension == "pdf")
        #expect(stored.book.name == "我的讲义")
        #expect(stored.book.totalChapterNum == 4)
        #expect(stored.book.coverUrl?.hasPrefix("data:image/png;base64,") == true)
        #expect(stored.chapters.map(\.title) == ["第一章", "第一章 · 第 2 页", "第二章", "小节"])
    }

    @Test func lockedOrBrokenPDFIsRefused() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let locked = directory.appendingPathComponent("加密.pdf")
        try makePDF(at: locked, pages: 1, password: "secret")
        #expect(throws: LocalPDFArchiveError.passwordProtected) {
            try LocalFixedPageBook.validate(locked)
        }
        let broken = directory.appendingPathComponent("坏文件.pdf")
        try Data("not a pdf".utf8).write(to: broken)
        #expect(throws: LocalPDFArchiveError.cannotReadDocument) {
            try LocalFixedPageBook.validate(broken)
        }
        #expect(LocalPDFArchive.isPDF(header: Data("%PDF-1.7\n".utf8)))
        #expect(!LocalPDFArchive.isPDF(header: Data("PK\u{3}\u{4}".utf8)))
    }

    @Test func fileServiceKeepsComicAndPDFFiles() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let comic = directory.appendingPathComponent("漫画.zip")
        try makeZip(at: comic, files: [("1.png", Self.png)])
        let pdf = directory.appendingPathComponent("讲义.pdf")
        try makePDF(at: pdf, pages: 2)
        let empty = directory.appendingPathComponent("资料.zip")
        try makeZip(at: empty, files: [("readme.txt", Data("hello".utf8))])

        let service = LocalFileService(directory: directory.appendingPathComponent("Library", isDirectory: true))
        let storedComic = try await service.importFile(from: comic)
        #expect(storedComic.lastPathComponent == "漫画.zip")
        let storedPDF = try await service.importFile(from: pdf)
        #expect(storedPDF.lastPathComponent == "讲义.pdf")
        await #expect(throws: LocalMangaArchiveError.noImagesFound) {
            try await service.importFile(from: empty)
        }
        let listed = try await service.list().map(\.url.lastPathComponent)
        #expect(Set(listed) == ["漫画.zip", "讲义.pdf"])
        // 删书时能删掉文件（文件在书库里、格式受支持）。
        let staged = try #require(try await service.stageRemoval(storedComic))
        try await service.finishRemoval(staged)
        #expect(!FileManager.default.fileExists(atPath: storedComic.path))
    }

    @Test func renamedEPUBZipIsStillImportedAsEPUB() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let markdown = directory.appendingPathComponent("随笔.md")
        try "# 第一章\n\n正文".write(to: markdown, atomically: true, encoding: .utf8)
        let epub = directory.appendingPathComponent("随笔.epub")
        try LocalBookConversion.convertToEPUB(source: markdown, destination: epub, fallbackTitle: "随笔")
        let renamed = directory.appendingPathComponent("随笔.zip")
        try FileManager.default.copyItem(at: epub, to: renamed)
        #expect(LocalMangaArchive.isEPUBContainer(renamed))

        let service = LocalFileService(directory: directory.appendingPathComponent("Library", isDirectory: true))
        let stored = try await service.importFile(from: renamed)
        #expect(stored.lastPathComponent == "随笔.epub")
        let report = try LocalBookService().importFile(at: renamed, into: directory.appendingPathComponent("Other", isDirectory: true))
        #expect(URL(string: report.book.bookUrl)?.pathExtension == "epub")
    }
}

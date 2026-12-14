import CoreGraphics
import Foundation
import Testing
import ZIPFoundation
import LegadoCore
@testable import LegadoAppModels

/// 本地书导入和「书名 + 作者」唯一索引的冲突（以前弹「本地书导入失败 / UNIQUE constraint failed: books.name, books.author」）。
/// 用真实的 SQLite 书架，和应用里一样走 importLocalFiles。
@MainActor
struct LocalImportConflictTests {
    private struct Sandbox {
        let root: URL
        let managed: URL
        let database: LegadoDatabase
        var repository: SQLiteBookRepository { SQLiteBookRepository(database: database) }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("import-conflict-" + UUID().uuidString, isDirectory: true)
            managed = root.appendingPathComponent("LocalBooks", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            database = try LegadoDatabase(url: root.appendingPathComponent("library.sqlite3"))
        }

        @MainActor func library() async -> BookLibraryModel {
            let model = BookLibraryModel(repository: repository, localDirectory: managed,
                                         chapterRepository: InMemoryBookChapterRepository())
            await model.load()
            return model
        }

        func managedFiles() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: managed.path)) ?? [])
                .filter { !$0.hasPrefix(".") }.sorted()
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func epub(at url: URL, title: String, author: String, body: String = "正文",
                      extraFiles: [(String, String)] = []) throws -> URL {
        try? FileManager.default.removeItem(at: url)
        let archive = try Archive(url: url, accessMode: .create)
        let files = [
            ("mimetype", "application/epub+zip"),
            ("META-INF/container.xml", #"<container><rootfiles><rootfile full-path="book.opf"/></rootfiles></container>"#),
            ("book.opf", #"<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>"# + title
                + #"</dc:title><dc:creator>"# + author
                + #"</dc:creator></metadata><manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>"#),
            ("c1.xhtml", "<html><head><title>第一章</title></head><body><h1>第一章</h1><p>\(body)</p></body></html>")
        ] + extraFiles
        for (path, value) in files {
            let data = Data(value.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return url
    }

    @Test func localBookWithSameNameAndAuthorAsSourceBookImports() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let online = Book(bookUrl: "https://source.test/book/1", name: "阴间商人", author: "道门老九", origin: "https://source.test")
        try await sandbox.repository.save([online])
        let library = await sandbox.library()
        let file = try epub(at: sandbox.root.appendingPathComponent("阴间商人.epub"), title: "阴间商人", author: "道门老九")

        await library.importLocalFiles([file])

        #expect(library.errorMessage == nil)
        #expect(library.books.count == 2)
        #expect(library.books.contains { $0.bookUrl == online.bookUrl })
        #expect(library.books.contains { $0.origin == "local" && $0.name == "阴间商人" && $0.author == "道门老九" })
        // 写进数据库的也是两本（重新打开书架还在）。
        let reloaded = await sandbox.library()
        #expect(reloaded.books.count == 2)
    }

    @Test func importingTheSameEPUBTwiceKeepsOneBookAndOneFile() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let library = await sandbox.library()
        let file = try epub(at: sandbox.root.appendingPathComponent("回归.epub"), title: "回归", author: "作者")

        await library.importLocalFiles([file])
        let first = try #require(library.books.first)
        await library.updateProgress(for: first, chapter: BookChapter(url: "c1", title: "第一章", bookUrl: first.bookUrl, index: 0), position: 3)
        await library.importLocalFiles([file])

        #expect(library.errorMessage == nil)
        #expect(library.books.count == 1)
        #expect(library.books.first?.bookUrl == first.bookUrl)
        #expect(sandbox.managedFiles().count == 1)
        let reloaded = await sandbox.library()
        #expect(reloaded.books.count == 1)
    }

    @Test func importingTheSameTXTTwiceKeepsItsNameAndOneFile() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let library = await sandbox.library()
        let file = sandbox.root.appendingPathComponent("阴间商人.txt")
        try Data("第一章 开始\n正文第一段。\n第二章 继续\n正文第二段。\n".utf8).write(to: file)

        await library.importLocalFiles([file])
        await library.importLocalFiles([file])

        #expect(library.errorMessage == nil)
        #expect(library.books.count == 1)
        #expect(library.books.first?.name == "阴间商人")
        #expect(sandbox.managedFiles() == ["阴间商人.txt"])
    }

    @Test func reimportingANewEditionReplacesTheOldFileAndKeepsProgress() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let library = await sandbox.library()
        let original = try epub(at: sandbox.root.appendingPathComponent("回归.epub"), title: "回归", author: "作者", body: "旧版本")
        await library.importLocalFiles([original])
        let first = try #require(library.books.first)
        await library.setBook(first, groupIDs: [8])
        await library.updateProgress(for: first, chapter: BookChapter(url: "c1", title: "第一章", bookUrl: first.bookUrl, index: 0), position: 7)

        let edition = try epub(at: sandbox.root.appendingPathComponent("回归.epub"), title: "回归", author: "作者", body: "新版本，内容不同")
        await library.importLocalFiles([edition])

        #expect(library.errorMessage == nil)
        #expect(library.books.count == 1)
        let stored = try #require(library.books.first)
        #expect(stored.bookUrl != first.bookUrl)
        #expect(stored.group == 8)
        #expect(stored.durChapterPos == 7)
        #expect(sandbox.managedFiles().count == 1)
    }

    // MARK: 同名同作者的不同格式、不同文件

    /// 1×1 的 PNG（漫画页）。
    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

    /// `pages` 页的 PDF（不带书名、作者）。
    private func pdf(at url: URL, pages: Int) throws -> URL {
        try? FileManager.default.removeItem(at: url)
        var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        for page in 0..<pages {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 20 + page * 10, y: 20, width: 50, height: 50))
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    /// 1 秒的静音 WAV（8 kHz、16 位、单声道）。
    private func wav(at url: URL) throws -> URL {
        let samples = 8_000
        let dataSize = UInt32(samples * 2)
        var data = Data()
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(36 + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append32(16)
        append16(1)
        append16(1)
        append32(8_000)
        append32(16_000)
        append16(2)
        append16(16)
        data.append(contentsOf: Array("data".utf8))
        append32(dataSize)
        data.append(Data(count: Int(dataSize)))
        try data.write(to: url)
        return url
    }

    private func comic(at url: URL, pages: Int) throws -> URL {
        try? FileManager.default.removeItem(at: url)
        let archive = try Archive(url: url, accessMode: .create)
        for page in 1...pages {
            let data = Self.png
            try archive.addEntry(with: "\(page).png", type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return url
    }

    @Test func pdfAndAudiobookWithTheSameNameAndAuthorCoexist() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let library = await sandbox.library()
        let document = try pdf(at: sandbox.root.appendingPathComponent("阴间商人.pdf"), pages: 2)
        let audio = try wav(at: sandbox.root.appendingPathComponent("阴间商人.wav"))

        await library.importLocalFiles([document])
        await library.importLocalFiles([audio])

        #expect(library.errorMessage == nil)
        #expect(library.books.count == 2)
        #expect(Set(library.books.map(\.name)) == ["阴间商人"])
        #expect(Set(library.books.compactMap(\.localFormat)) == ["pdf", "audio"])
        #expect(sandbox.managedFiles().count == 2)
        let reloaded = await sandbox.library()
        #expect(reloaded.books.count == 2)
    }

    @Test func twoDifferentEPUBFilesWithTheSameTitleCoexist() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let library = await sandbox.library()
        let first = try epub(at: sandbox.root.appendingPathComponent("回归.epub"), title: "回归", author: "作者", body: "第一版")
        let second = try epub(at: sandbox.root.appendingPathComponent("回归-修订版.epub"), title: "回归", author: "作者", body: "修订版")

        await library.importLocalFiles([first])
        await library.importLocalFiles([second])

        #expect(library.errorMessage == nil)
        #expect(library.books.count == 2)
        #expect(sandbox.managedFiles().count == 2)
    }

    @Test func reimportingANewPDFEditionReplacesTheOldFile() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let library = await sandbox.library()
        let original = try pdf(at: sandbox.root.appendingPathComponent("回归.pdf"), pages: 1)
        await library.importLocalFiles([original])
        let first = try #require(library.books.first)
        #expect(first.name == "回归")
        await library.setBook(first, groupIDs: [8])
        await library.updateProgress(for: first, chapter: BookChapter(url: "page:0", title: "第 1 页", bookUrl: first.bookUrl, index: 0), position: 5)

        // 书库里已有「回归.pdf」，新版本存成「回归 (2).pdf」：书名仍是「回归」，接回原来那条记录。
        let edition = try pdf(at: sandbox.root.appendingPathComponent("回归.pdf"), pages: 3)
        await library.importLocalFiles([edition])

        #expect(library.errorMessage == nil)
        #expect(library.books.count == 1)
        let stored = try #require(library.books.first)
        #expect(stored.name == "回归")
        #expect(stored.bookUrl != first.bookUrl)
        #expect(stored.group == 8)
        #expect(stored.durChapterPos == 5)
        #expect(sandbox.managedFiles().count == 1)
    }

    @Test func reimportingTheOriginalComicReattachesALegacyComicEPUB() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let library = await sandbox.library()
        // 旧版本把漫画导入时转成的 EPUB（带 OPS/style/comic.css），作者为空。
        let legacy = try epub(at: sandbox.root.appendingPathComponent("漫画.epub"), title: "漫画", author: "",
                              extraFiles: [("OPS/style/comic.css", "img { width: 100%; }")])
        await library.importLocalFiles([legacy])
        let first = try #require(library.books.first)
        #expect(first.name == "漫画")
        await library.updateProgress(for: first, chapter: BookChapter(url: "c1", title: "第一章", bookUrl: first.bookUrl, index: 0), position: 2)

        let original = try comic(at: sandbox.root.appendingPathComponent("漫画.cbz"), pages: 3)
        await library.importLocalFiles([original])

        #expect(library.errorMessage == nil)
        #expect(library.books.count == 1)
        let stored = try #require(library.books.first)
        #expect(stored.bookUrl.hasSuffix(".cbz"))
        #expect(stored.durChapterPos == 2)
        #expect(sandbox.managedFiles() == ["漫画.cbz"])
    }
}

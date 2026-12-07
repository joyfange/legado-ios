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

    private func epub(at url: URL, title: String, author: String, body: String = "正文") throws -> URL {
        try? FileManager.default.removeItem(at: url)
        let archive = try Archive(url: url, accessMode: .create)
        let files = [
            ("mimetype", "application/epub+zip"),
            ("META-INF/container.xml", #"<container><rootfiles><rootfile full-path="book.opf"/></rootfiles></container>"#),
            ("book.opf", #"<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>"# + title
                + #"</dc:title><dc:creator>"# + author
                + #"</dc:creator></metadata><manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>"#),
            ("c1.xhtml", "<html><head><title>第一章</title></head><body><h1>第一章</h1><p>\(body)</p></body></html>")
        ]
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
}

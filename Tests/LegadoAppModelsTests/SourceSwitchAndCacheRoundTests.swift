import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

/// 换源页行菜单排序、打开书时自动换源、登录后重试、阅读页缓存（复用书籍详情的下载）、删书连带删标注。
@MainActor
struct SourceSwitchAndCacheRoundTests {
    // MARK: 置顶 / 置底

    @Test func edgeOrderMovesBeyondExistingOrders() {
        let top = SourceLibraryModel.edgeOrder(others: [3, -2, 7], top: true)
        let bottom = SourceLibraryModel.edgeOrder(others: [3, -2, 7], top: false)
        let alone = SourceLibraryModel.edgeOrder(others: [], top: true)
        #expect(top == -3)
        #expect(bottom == 8)
        #expect(alone == 0)
    }

    // MARK: 自动换源判断

    @Test func unavailableMeansDeletedOrDisabled() {
        var source = BookSource(bookSourceUrl: "https://a.test", bookSourceName: "A")
        #expect(!ReaderAutoSourcePolicy.isUnavailable(source))
        source.enabled = false
        #expect(ReaderAutoSourcePolicy.isUnavailable(source))
        #expect(ReaderAutoSourcePolicy.isUnavailable(nil))
    }

    @Test func retriesChapterAfterLoginWhenFailedOrLoginChanged() {
        #expect(ReaderAutoSourcePolicy.shouldRetryAfterLogin(chapterFailed: true, stampBefore: "a", stampAfter: "a"))
        #expect(ReaderAutoSourcePolicy.shouldRetryAfterLogin(chapterFailed: false, stampBefore: "a", stampAfter: "b"))
        #expect(ReaderAutoSourcePolicy.shouldRetryAfterLogin(chapterFailed: false, stampBefore: nil, stampAfter: "b"))
        #expect(!ReaderAutoSourcePolicy.shouldRetryAfterLogin(chapterFailed: false, stampBefore: "a", stampAfter: "a"))
        #expect(!ReaderAutoSourcePolicy.shouldRetryAfterLogin(chapterFailed: false, stampBefore: nil, stampAfter: nil))
    }

    @Test(.timeLimit(.minutes(1))) func openingBookWithDeletedSourceSwitchesAndKeepsChapterByTitle() async throws {
        var book = Book(bookUrl: "https://gone.test/book", name: "书", author: "林舟", origin: "https://gone.test")
        book.durChapterIndex = 0
        book.durChapterTitle = "第二章"
        book.totalChapterNum = 1
        var replacement = BookSource(bookSourceUrl: "https://new.test", bookSourceName: "新源")
        replacement.searchUrl = "/search"
        let candidate = SearchBook(bookURL: "https://new.test/book", origin: replacement.bookSourceUrl,
                                   originName: "新源", type: 0, name: "书", author: "林舟")
        let loader = RoundSwitchLoader(chapters: [
            BookChapter(url: "https://new.test/1", title: "第一章", bookUrl: "https://new.test/book", index: 0),
            BookChapter(url: "https://new.test/2", title: "第二章", bookUrl: "https://new.test/book", index: 1)
        ])
        let service = BookSourceSwitchService(
            searcher: RoundSwitchSearch(outcomes: [.init(sourceID: replacement.bookSourceUrl, books: [candidate], diagnostics: [])]),
            detailLoader: loader, chapterLoader: loader, contentLoader: loader,
            chapterRepository: InMemoryBookChapterRepository()
        )
        let model = BookshelfReadViewModel(
            updateCoordinator: .init(repository: InMemoryBookChapterRepository()),
            switchService: service
        )
        let persisted = PersistRecorder()
        await model.load(book: book, source: nil, autoChange: .init(
            sources: [replacement], enabled: true, checkAuthor: true,
            persist: { old, replacement in persisted.record(old: old, new: replacement.bookUrl) }
        ))

        let resolved = try #require(model.resolvedBook)
        #expect(model.resolvedSource?.id == replacement.id)
        #expect(resolved.bookUrl == "https://new.test/book")
        #expect(resolved.durChapterIndex == 1)
        #expect(resolved.durChapterTitle == "第二章")
        #expect(model.chapters.count == 2)
        #expect(persisted.old == book.bookUrl)
        #expect(persisted.new == "https://new.test/book")
        let notice = model.autoSourceNotice ?? ""
        let mentionsSource = notice.contains("新源")
        #expect(mentionsSource)
        #expect(model.errorMessage == nil)
    }

    @Test(.timeLimit(.minutes(1))) func autoChangeOffKeepsOldErrorAndFailureIsReported() async {
        let book = Book(bookUrl: "https://gone.test/book", name: "书", origin: "https://gone.test")
        let service = BookSourceSwitchService(
            searcher: RoundSwitchSearch(outcomes: []),
            chapterRepository: InMemoryBookChapterRepository()
        )
        var other = BookSource(bookSourceUrl: "https://other.test", bookSourceName: "别的源")
        other.searchUrl = "/search"

        let off = BookshelfReadViewModel(updateCoordinator: .init(repository: InMemoryBookChapterRepository()), switchService: service)
        await off.load(book: book, source: nil, autoChange: .init(sources: [other], enabled: false, checkAuthor: false,
                                                                 persist: { _, _ in }))
        #expect(off.autoSourceNotice == nil)
        #expect(off.errorMessage != nil)

        let failing = BookshelfReadViewModel(updateCoordinator: .init(repository: InMemoryBookChapterRepository()), switchService: service)
        await failing.load(book: book, source: nil, autoChange: .init(sources: [other], enabled: true, checkAuthor: false,
                                                                     persist: { _, _ in }))
        let message = failing.errorMessage ?? ""
        let explainsFailure = message.contains("自动换源失败")
        #expect(explainsFailure)
        #expect(failing.resolvedBook == nil)
    }

    // MARK: 阅读页缓存

    @Test func readerCacheUsesLoadedChaptersWithoutRefetching() {
        let source = BookSource(bookSourceUrl: "https://s.test", bookSourceName: "源")
        let book = Book(bookUrl: "https://s.test/book", name: "书", origin: source.bookSourceUrl)
        let model = BookDetailViewModel(book: book, source: source, allowsAutoSourceFallback: false)
        let chapters = (0..<5).map { BookChapter(url: "https://s.test/\($0)", title: "第\($0)章", bookUrl: book.bookUrl, index: $0) }
        model.useLoadedChapters(chapters)
        #expect(model.state == .ready)
        #expect(model.chapters.count == 5)
        // 已经有目录时不会被空目录覆盖。
        model.useLoadedChapters([])
        #expect(model.chapters.count == 5)
    }

    // MARK: 删书连带删标注

    @Test func removingBookDeletesItsAnnotations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("legado.sqlite3"))
        let kept = Book(bookUrl: "file:///kept.epub", name: "留下", origin: "local")
        let removed = Book(bookUrl: "file:///removed.epub", name: "删掉", origin: "local")
        try await database.saveAnnotation(BookAnnotation(id: "r", bookUrl: removed.bookUrl, chapterHref: "a.xhtml",
                                                         spineIndex: 0, start: 0, length: 2, text: "重点", createdAt: 1))
        try await database.saveAnnotation(BookAnnotation(id: "k", bookUrl: kept.bookUrl, chapterHref: "a.xhtml",
                                                         spineIndex: 0, start: 0, length: 2, text: "保留", createdAt: 2))
        let model = BookLibraryModel(
            repository: InMemoryBookRepository(books: [kept, removed]),
            chapterRepository: InMemoryBookChapterRepository(),
            annotationDatabase: database
        )
        await model.load()
        await model.remove(bookURL: removed.bookUrl)

        let removedLeft = try await database.loadAnnotations(bookURL: removed.bookUrl)
        let keptLeft = try await database.loadAnnotations(bookURL: kept.bookUrl)
        #expect(removedLeft.isEmpty)
        #expect(keptLeft.count == 1)

        // 批量删除（按位置）也一样。
        let index = try #require(model.books.firstIndex { $0.bookUrl == kept.bookUrl })
        await model.remove(at: IndexSet(integer: index))
        let keptAfter = try await database.loadAnnotations(bookURL: kept.bookUrl)
        #expect(keptAfter.isEmpty)
    }
}

@MainActor
private final class PersistRecorder {
    var old: String?
    var new: String?
    func record(old: String, new: String) {
        self.old = old
        self.new = new
    }
}

private struct RoundSwitchSearch: BookSourceSearching {
    let outcomes: [SourceSearchOutcome]
    func search(keyword: String, page: Int, sources: [BookSource]) async -> BookSearchReport {
        .init(books: [], outcomes: outcomes)
    }
}

private struct RoundSwitchLoader: BookDetailLoading, ChapterListLoading, ChapterContentLoading {
    let chapters: [BookChapter]
    func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        .init(book: Book(bookUrl: searchBook.bookURL, name: searchBook.name, author: searchBook.author, origin: source.bookSourceUrl))
    }
    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        .init(chapters: chapters)
    }
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        .init(content: "正文")
    }
}

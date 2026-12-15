import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

/// 书源导出 / 多选，以及在线阅读「目录过期自动重取」「章节网页地址」「付费锁」的纯逻辑。
@MainActor
struct SourceAndOnlineReaderGapTests {
    private func makeSource(_ id: Int, group: String? = nil) -> BookSource {
        var source = BookSource(bookSourceUrl: "https://s\(id).example.test", bookSourceName: "源\(id)")
        source.bookSourceGroup = group
        source.searchUrl = "/search?q={{key}}"
        source.variableComment = "填写 token"
        return source
    }

    // MARK: 导出

    @Test func exportDataRoundTripsAsLegadoArray() throws {
        let sources = [makeSource(1, group: "甲"), makeSource(2)]
        let data = try SourceLibraryModel.exportData(sources)
        let decoded = try JSONDecoder().decode([BookSource].self, from: data)
        #expect(decoded.map(\.bookSourceUrl) == sources.map(\.bookSourceUrl))
        #expect(decoded.first?.bookSourceGroup == "甲")
        #expect(decoded.first?.variableComment == "填写 token")
        let text = String(decoding: data, as: UTF8.self)
        let isArray = text.hasPrefix("[")
        #expect(isArray)
        // 网址里的斜杠不转义，方便别的阅读应用和人读。
        let keepsSlashes = text.contains("https://s1.example.test")
        #expect(keepsSlashes)
        // 导入器认得导出的文件。
        let inspected = try BookSourceImporter().inspect(data)
        #expect(inspected.sources.count + inspected.rejected.count == 2)
    }

    @Test func exportTextUsesObjectForSingleSourceAndArrayForSeveral() throws {
        let single = try SourceLibraryModel.exportText([makeSource(1)])
        let isObject = single.hasPrefix("{")
        #expect(isObject)
        let one = try JSONDecoder().decode(BookSource.self, from: Data(single.utf8))
        #expect(one.bookSourceName == "源1")
        let many = try SourceLibraryModel.exportText([makeSource(1), makeSource(2)])
        let manyIsArray = many.hasPrefix("[")
        #expect(manyIsArray)
    }

    @Test func exportFileNameDropsUnsafeCharacters() {
        #expect(SourceLibraryModel.exportFileName("bookSource") == "bookSource.json")
        #expect(SourceLibraryModel.exportFileName("bookSource-a/b:c") == "bookSource-a_b_c.json")
        #expect(SourceLibraryModel.exportFileName("  ") == "bookSource.json")
    }

    @Test func writeExportFileProducesReadableJSON() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try SourceLibraryModel.writeExportFile([makeSource(3)], name: "bookSource-分组", directory: directory)
        #expect(url.lastPathComponent == "bookSource-分组.json")
        let decoded = try JSONDecoder().decode([BookSource].self, from: Data(contentsOf: url))
        #expect(decoded.map(\.bookSourceName) == ["源3"])
    }

    @Test func selectedAndGroupSourcesKeepLibraryOrder() async {
        let model = SourceLibraryModel.demo(sources: [makeSource(1, group: "甲"), makeSource(2), makeSource(3, group: "甲")])
        await model.load()
        let picked = model.sourcesWithIDs(["https://s3.example.test", "https://s1.example.test"])
        #expect(picked.map(\.bookSourceName) == ["源1", "源3"])
        #expect(model.sourcesInGroup("甲").map(\.bookSourceName) == ["源1", "源3"])
    }

    // MARK: 多选

    @Test func invertSelectionFlipsOnlyVisibleSources() {
        let visible = ["a", "b", "c"]
        #expect(SourceLibraryModel.invertedSelection(["a"], visibleIDs: visible) == ["b", "c"])
        #expect(SourceLibraryModel.invertedSelection([], visibleIDs: visible) == ["a", "b", "c"])
        #expect(SourceLibraryModel.invertedSelection(["a", "b", "c"], visibleIDs: visible).isEmpty)
        // 被筛选掉、看不见的已选项不保留，避免误删看不见的书源。
        #expect(SourceLibraryModel.invertedSelection(["x", "a"], visibleIDs: visible) == ["b", "c"])
    }

    @Test func enableAndDisableAllSources() async {
        var disabled = makeSource(2)
        disabled.enabled = false
        let model = SourceLibraryModel.demo(sources: [makeSource(1), disabled])
        await model.load()
        await model.setAllEnabled(true)
        let allOn = model.sources.allSatisfy { $0.enabled }
        #expect(allOn)
        await model.setAllEnabled(false)
        let allOff = model.sources.allSatisfy { !$0.enabled }
        #expect(allOff)
    }

    @Test func batchDeleteRemovesOnlySelectedSources() async {
        let model = SourceLibraryModel.demo(sources: [makeSource(1), makeSource(2), makeSource(3)])
        await model.load()
        await model.remove(sourceIDs: ["https://s1.example.test", "https://s3.example.test"])
        #expect(model.sources.map(\.bookSourceName) == ["源2"])
    }

    // MARK: 目录过期

    @Test func staleTOCTrackerNeedsThreeDistinctChapters() {
        var tracker = ReaderStaleTOCTracker()
        var results: [Bool] = []
        for index in [4, 4, 5, 5, 6] { results.append(tracker.recordFailure(chapterIndex: index)) }
        #expect(results == [false, false, false, false, true])
        #expect(tracker.hasRevalidated)
        // 每次打开书只重取一次。
        var later: [Bool] = []
        for index in [7, 8, 9] { later.append(tracker.recordFailure(chapterIndex: index)) }
        #expect(later == [false, false, false])
    }

    @Test func staleTOCTrackerResetsAfterASuccessfulChapter() {
        var tracker = ReaderStaleTOCTracker()
        var results: [Bool] = []
        for index in [1, 2] { results.append(tracker.recordFailure(chapterIndex: index)) }
        tracker.recordSuccess()
        let emptied = tracker.failedChapters.isEmpty
        for index in [3, 4, 5] { results.append(tracker.recordFailure(chapterIndex: index)) }
        #expect(emptied)
        #expect(results == [false, false, false, false, true])
    }

    @Test func readerRequestsTOCRevalidationOnceAfterRepeatedFailures() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chapters = (0..<20).map { BookChapter(url: "chapter\($0)", title: "第\($0)章", bookUrl: "book", index: $0) }
        let model = ReaderViewModel(book: Book(bookUrl: "book", name: "书", origin: "source"), chapters: chapters,
                                    initialIndex: 0, source: .init(bookSourceUrl: "source", bookSourceName: "源"),
                                    service: FailingChapterLoader(), cache: .init(directory: directory))
        #expect(model.staleTOCRevalidationRequest == 0)
        for index in [0, 5, 10, 15] {
            model.select(index: index)
            await model.load(rules: [])
            #expect(model.currentChapterError != nil)
        }
        #expect(model.staleTOCRevalidationRequest == 1)
    }

    @Test func bookVariableUpdatesTheBookBeingRead() {
        let model = ReaderViewModel(book: Book(bookUrl: "book", name: "书", origin: "source"),
                                    chapters: [BookChapter(url: "c", title: "一", bookUrl: "book", index: 0)],
                                    initialIndex: 0, source: .init(bookSourceUrl: "source", bookSourceName: "源"))
        model.updateBookVariable(#"{"custom":"abc"}"#)
        #expect(model.book.variable == #"{"custom":"abc"}"#)
    }

    // MARK: 章节网页地址、付费锁

    @Test func chapterWebURLResolvesRelativeAddressesAndDropsRequestOptions() {
        let book = "https://www.example.test/book/12/"
        #expect(ReaderChapterLink.webURL(chapterURL: "/chapter/1.html", bookURL: book)?.absoluteString
                == "https://www.example.test/chapter/1.html")
        #expect(ReaderChapterLink.webURL(chapterURL: "2.html", bookURL: book)?.absoluteString
                == "https://www.example.test/book/12/2.html")
        #expect(ReaderChapterLink.webURL(chapterURL: #"https://api.example.test/c?id=3,{"method":"POST","body":"a=1"}"#, bookURL: book)?.absoluteString
                == "https://api.example.test/c?id=3")
        #expect(ReaderChapterLink.webURL(chapterURL: "javascript:void(0)", bookURL: book) == nil)
        #expect(ReaderChapterLink.webURL(chapterURL: "", bookURL: book) == nil)
        #expect(ReaderChapterLink.webURL(chapterURL: "chapter1", bookURL: "local") == nil)
    }

    @Test func vipLockSymbol() {
        #expect(ReaderChapterLink.lockSymbol(isVip: false, isPay: false) == nil)
        #expect(ReaderChapterLink.lockSymbol(isVip: true, isPay: false) == "lock.fill")
        #expect(ReaderChapterLink.lockSymbol(isVip: true, isPay: true) == "lock.open")
    }
}

private struct FailingChapterLoader: ChapterContentLoading {
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        .init(diagnostics: [.init(severity: .error, code: "test.fail", message: "HTTP 404", rule: chapter.url)])
    }
}

import Foundation
import Testing
@testable import LegadoCore

struct BookSourceSwitchServiceTests {
    @Test(arguments: [false, true]) func refusesPartiallyLoadedDirectoryOrBody(directoryFailed: Bool) async {
        let repository = InMemoryBookChapterRepository()
        let diagnostic = RuleDiagnostic(severity: .error, code: "request.failed", message: "分页加载失败", rule: "next")
        let loader = StubSwitchLoader(
            chapters: [BookChapter(url: "chapter", title: "第一章", bookUrl: "new", index: 0)],
            diagnostics: directoryFailed ? [diagnostic] : []
        )
        let service = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader,
                                              contentLoader: SwitchContentLoader(diagnostics: directoryFailed ? [] : [diagnostic]),
                                              chapterRepository: repository)
        let report = await service.prepareSwitch(current: Book(bookUrl: "old", name: "书", origin: "old"),
            candidate: SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书"),
            source: BookSource(bookSourceUrl: "new", bookSourceName: "新源"))

        #expect(report == nil)
        #expect(await repository.load(bookURL: "new").isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func automaticRecoveryUsesEarlyValidSourceWithoutWaitingForSlowSources() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: SourceSearchOutcome.self)
        defer { continuation.finish() }
        let loader = CandidateAwareSwitchLoader()
        let service = BookSourceSwitchService(searcher: StreamingSwitchSearch(stream: stream),
                                              detailLoader: loader, chapterLoader: loader,
                                              contentLoader: SwitchContentLoader(),
                                              chapterRepository: InMemoryBookChapterRepository())
        var source = BookSource(bookSourceUrl: "valid", bookSourceName: "好源")
        source.searchUrl = "/search"
        let candidate = SearchBook(bookURL: "valid-book", origin: "valid", originName: "好源", type: 0, name: "书")
        continuation.yield(.init(sourceID: "valid", books: [candidate], diagnostics: []))
        let result = await service.firstAvailableSource(for: Book(bookUrl: "old-book", name: "书", origin: "old"), sources: [source])
        #expect(result?.source.id == "valid")
        #expect(result?.report.chapters.first?.title == "有效目录")
    }

    @Test(.timeLimit(.minutes(1))) func streamsCandidatesBeforeAllSourcesFinishAndKeepsDistinctOrigins() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: SourceSearchOutcome.self)
        defer { continuation.finish() }
        let service = BookSourceSwitchService(searcher: StreamingSwitchSearch(stream: stream))
        let book = Book(bookUrl: "old-book", name: "书", author: "作者", origin: "old")
        let sources = ["a", "b"].map { id in
            var source = BookSource(bookSourceUrl: id, bookSourceName: id)
            source.searchUrl = "/search"
            return source
        }
        var iterator = await service.candidateUpdates(for: book, sources: sources).makeAsyncIterator()
        let first = SearchBook(bookURL: "shared-url", origin: "a", originName: "A", type: 0, name: "书", author: "作者")
        continuation.yield(.init(sourceID: "a", books: [first], diagnostics: []))
        let early = try #require(await iterator.next())
        #expect(early.map(\.book.origin) == ["a"])
        var second = first
        second.origin = "b"
        continuation.yield(.init(sourceID: "b", books: [second, second], diagnostics: []))
        let updated = try #require(await iterator.next())
        #expect(Set(updated.map(\.book.origin)) == ["a", "b"])
        #expect(Set(updated.map(\.id)).count == 2)
        continuation.finish()
        #expect(await iterator.next() == nil)
    }

    @Test func ranksExactAuthorAndExcludesCurrentSource() async {
        var current = Book(bookUrl: "old", name: "长夜里的灯", author: "林舟", origin: "old-source")
        current.originName = "旧源"
        let exact = SearchBook(bookURL: "new-a", origin: "source-a", originName: "甲源", type: 0, name: "长夜里的灯", author: "作者：林舟")
        let otherAuthor = SearchBook(bookURL: "new-b", origin: "source-b", originName: "乙源", type: 0, name: "长夜里的灯", author: "另一位")
        let wrongTitle = SearchBook(bookURL: "new-c", origin: "source-c", originName: "丙源", type: 0, name: "长夜的灯", author: "林舟")
        let report = BookSearchReport(books: [], outcomes: [
            .init(sourceID: "source-a", books: [exact], diagnostics: []),
            .init(sourceID: "source-b", books: [otherAuthor], diagnostics: []),
            .init(sourceID: "source-c", books: [wrongTitle], diagnostics: [])
        ])
        let service = BookSourceSwitchService(searcher: StubSwitchSearch(report: report))
        let sources = ["old-source", "source-a", "source-b", "source-c"].map {
            var source = BookSource(bookSourceUrl: $0, bookSourceName: $0)
            source.searchUrl = "/search"
            return source
        }

        let candidates = await service.candidates(for: current, sources: sources)

        #expect(candidates.map(\.book.bookURL) == ["new-a", "new-b"])
        #expect(candidates[0].score > candidates[1].score)
    }

    @Test func preservesCharacterPositionWhenChapterTitleMatches() {
        var current = Book(bookUrl: "old", name: "书", origin: "old")
        current.customTag = "收藏"
        current.group = 8
        current.totalChapterNum = 10
        current.durChapterIndex = 4
        current.durChapterTitle = "第五章 · 重逢"
        current.durChapterPos = 388
        current.durChapterTime = 77
        var readConfig = BookReadConfig()
        readConfig.pageAnim = 3
        readConfig.useReplaceRule = false
        current.readConfig = readConfig
        let replacement = Book(bookUrl: "new", name: "书", origin: "new")
        let chapters = (0..<8).map {
            BookChapter(url: "n\($0)", title: $0 == 6 ? "第五章 重逢" : "第\($0)章", bookUrl: "new", index: $0)
        }

        let report = BookSourceProgressMapper().migrate(current: current, replacement: replacement, chapters: chapters, now: 100)

        #expect(report.exactChapterMatch)
        #expect(report.book.durChapterIndex == 6)
        #expect(report.book.durChapterPos == 388)
        #expect(report.book.durChapterTime == 77)
        #expect(report.book.customTag == "收藏")
        #expect(report.book.group == 8)
        #expect(report.book.readConfig == current.readConfig)
    }

    @Test func fallsBackToRelativeProgressAndResetsCharacterOffset() {
        var current = Book(bookUrl: "old", name: "书", origin: "old")
        current.totalChapterNum = 11
        current.durChapterIndex = 5
        current.durChapterTitle = "旧目录章节"
        current.durChapterPos = 999
        let replacement = Book(bookUrl: "new", name: "书", origin: "new")
        let chapters = (0..<21).map { BookChapter(url: "n\($0)", title: "新\($0)", bookUrl: "new", index: $0) }

        let report = BookSourceProgressMapper().migrate(current: current, replacement: replacement, chapters: chapters, now: 100)

        #expect(!report.exactChapterMatch)
        #expect(report.book.durChapterIndex == 10)
        #expect(report.book.durChapterPos == 0)
    }

    @Test func refusesSwitchWhenCandidateDirectoryCannotBeLoaded() async {
        let repository = InMemoryBookChapterRepository()
        let service = BookSourceSwitchService(
            searcher: StubSwitchSearch(report: .init(books: [], outcomes: [])),
            detailLoader: StubSwitchLoader(chapters: []),
            chapterLoader: StubSwitchLoader(chapters: []),
            chapterRepository: repository
        )
        let current = Book(bookUrl: "old", name: "书", origin: "old")
        let candidate = SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书")
        let source = BookSource(bookSourceUrl: "new", bookSourceName: "新源")

        #expect(await service.prepareSwitch(current: current, candidate: candidate, source: source) == nil)
        #expect(await repository.load(bookURL: "new").isEmpty)
    }

    @Test func automaticallySkipsBrokenCandidateAndUsesFirstValidDirectory() async {
        let broken = SearchBook(bookURL: "broken-book", origin: "broken", originName: "A 坏源", type: 0, name: "书")
        let valid = SearchBook(bookURL: "valid-book", origin: "valid", originName: "B 好源", type: 0, name: "书")
        let search = StubSwitchSearch(report: .init(books: [], outcomes: [
            .init(sourceID: "broken", books: [broken], diagnostics: []),
            .init(sourceID: "valid", books: [valid], diagnostics: [])
        ]))
        let loader = CandidateAwareSwitchLoader()
        let service = BookSourceSwitchService(
            searcher: search,
            detailLoader: loader,
            chapterLoader: loader,
            contentLoader: SwitchContentLoader(),
            chapterRepository: InMemoryBookChapterRepository()
        )
        let current = Book(bookUrl: "old-book", name: "书", origin: "old")
        let sources = ["old", "broken", "valid"].map { id in
            var source = BookSource(bookSourceUrl: id, bookSourceName: id)
            source.searchUrl = "/search"
            return source
        }

        let available = await service.firstAvailableSource(for: current, sources: sources, now: 100)

        #expect(available?.source.bookSourceUrl == "valid")
        #expect(available?.report.chapters.map(\.title) == ["有效目录"])
    }

    @Test func refusesCandidateWithDirectoryButNoBodyWithoutSavingItsDirectory() async {
        let repository = InMemoryBookChapterRepository()
        let chapter = BookChapter(url: "new/1", title: "第一章", bookUrl: "new", index: 0)
        let loader = StubSwitchLoader(chapters: [chapter])
        for body in ["", " \n\t"] {
            let service = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader,
                                                  contentLoader: SwitchContentLoader(body: body), chapterRepository: repository)
            let report = await service.prepareSwitch(
                current: Book(bookUrl: "old", name: "书", origin: "old"),
                candidate: SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书"),
                source: BookSource(bookSourceUrl: "new", bookSourceName: "新源")
            )
            #expect(report == nil)
            #expect(await repository.load(bookURL: "new").isEmpty)
        }
    }

    @Test func automaticRecoverySkipsSearchableSourcesWithDirectoriesButBrokenBodies() async throws {
        let candidates = ["broken-body", "valid"].map {
            SearchBook(bookURL: $0 + "-book", origin: $0, originName: $0, type: 0, name: "书")
        }
        let sources = candidates.map { candidate in
            var source = BookSource(bookSourceUrl: candidate.origin, bookSourceName: candidate.originName)
            source.searchUrl = "/search"
            return source
        }
        let loader = StubSwitchLoader(chapters: [BookChapter(url: "chapter", title: "第一章", bookUrl: "new", index: 0)])
        let service = BookSourceSwitchService(
            searcher: StubSwitchSearch(report: .init(books: [], outcomes: candidates.map {
                .init(sourceID: $0.origin, books: [$0], diagnostics: [])
            })), detailLoader: loader, chapterLoader: loader, contentLoader: SwitchContentLoader(),
            chapterRepository: InMemoryBookChapterRepository()
        )
        let available = try #require(await service.firstAvailableSource(for: Book(bookUrl: "old", name: "书", origin: "old"), sources: sources))
        #expect(available.source.id == "valid")
        #expect(available.report.verifiedContent?.content == "验证后的正文")
    }

    @Test func validatesMappedChapterWithNextReadableURLAndKeepsReadingPosition() async throws {
        var current = Book(bookUrl: "old", name: "书", origin: "old")
        current.durChapterTitle = "第二章"
        current.durChapterPos = 88
        var volume = BookChapter(url: "volume", title: "卷二", bookUrl: "new", index: 2)
        volume.isVolume = true
        let chapters = [BookChapter(url: "first", title: "第一章", bookUrl: "new", index: 0),
                        BookChapter(url: "second", title: "第二章", bookUrl: "new", index: 1), volume,
                        BookChapter(url: "third", title: "第三章", bookUrl: "new", index: 3)]
        let loader = StubSwitchLoader(chapters: chapters)
        let contentLoader = RecordingSwitchContentLoader()
        let service = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader, contentLoader: contentLoader,
                                              chapterRepository: InMemoryBookChapterRepository())
        let report = try #require(await service.prepareSwitch(current: current,
            candidate: SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书"),
            source: BookSource(bookSourceUrl: "new", bookSourceName: "新源")))
        #expect(await contentLoader.chapterURL == "second")
        #expect(await contentLoader.nextURL == "third")
        #expect(report.book.durChapterPos == 88)
        #expect(report.verifiedContent?.content == "验证后的正文")
    }

    @Test func authorCheckIgnoresPrefixesAndRequiresCompatibleAuthor() {
        #expect(SourceSwitchMatching.authorMatches("作者：林舟", bookAuthor: "林舟"))
        #expect(SourceSwitchMatching.authorMatches("林舟 著", bookAuthor: "林舟"))
        #expect(!SourceSwitchMatching.authorMatches("另一位", bookAuthor: "林舟"))
        #expect(!SourceSwitchMatching.authorMatches("", bookAuthor: "林舟"))
        // 书本身没有作者：不拦。
        #expect(SourceSwitchMatching.authorMatches("任何人", bookAuthor: ""))
    }

    @Test func checkAuthorDropsCandidatesWithOtherAuthors() async {
        let current = Book(bookUrl: "old", name: "长夜里的灯", author: "林舟", origin: "old-source")
        let exact = SearchBook(bookURL: "new-a", origin: "source-a", originName: "甲源", type: 0, name: "长夜里的灯", author: "作者：林舟")
        let other = SearchBook(bookURL: "new-b", origin: "source-b", originName: "乙源", type: 0, name: "长夜里的灯", author: "另一位")
        let report = BookSearchReport(books: [], outcomes: [
            .init(sourceID: "source-a", books: [exact], diagnostics: [], elapsedMs: 120),
            .init(sourceID: "source-b", books: [other], diagnostics: [], elapsedMs: 80)
        ])
        let service = BookSourceSwitchService(searcher: StubSwitchSearch(report: report))
        let sources = ["source-a", "source-b"].map {
            var source = BookSource(bookSourceUrl: $0, bookSourceName: $0)
            source.searchUrl = "/search"
            return source
        }
        let loose = await service.candidates(for: current, sources: sources)
        let strict = await service.candidates(for: current, sources: sources, checkAuthor: true)
        let looseURLs = loose.map(\.book.bookURL)
        let strictURLs = strict.map(\.book.bookURL)
        #expect(looseURLs == ["new-a", "new-b"])
        #expect(strictURLs == ["new-a"])
        let respond = strict.first?.respondMs
        #expect(respond == 120)
    }

    @Test(.timeLimit(.minutes(1))) func searchProgressCountsSearchedSources() async {
        let candidate = SearchBook(bookURL: "a-book", origin: "a", originName: "A", type: 0, name: "书")
        let report = BookSearchReport(books: [], outcomes: [
            .init(sourceID: "a", books: [candidate], diagnostics: []),
            .init(sourceID: "b", books: [], diagnostics: [])
        ])
        let service = BookSourceSwitchService(searcher: StubSwitchSearch(report: report))
        let sources = ["old", "a", "b"].map {
            var source = BookSource(bookSourceUrl: $0, bookSourceName: $0)
            source.searchUrl = "/search"
            return source
        }
        var updates: [BookSourceSearchProgress] = []
        for await update in await service.candidateProgress(for: Book(bookUrl: "old-book", name: "书", origin: "old"), sources: sources) {
            updates.append(update)
        }
        let searched = updates.map(\.searched)
        let totals = Set(updates.map(\.total))
        #expect(searched == [0, 1, 2])
        #expect(totals == [2])
        let lastCount = updates.last?.candidates.count
        #expect(lastCount == 1)
    }

    @Test func filterMatchesSourceNameOrLatestChapter() {
        var book = SearchBook(bookURL: "u", origin: "o", originName: "笔趣阁", type: 0, name: "书")
        book.latestChapterTitle = "第一百章 Finale"
        let candidate = BookSourceCandidate(book: book, score: 0)
        #expect(SourceSwitchMatching.matches(candidate, filter: ""))
        #expect(SourceSwitchMatching.matches(candidate, filter: " 笔趣 "))
        #expect(SourceSwitchMatching.matches(candidate, filter: "finale"))
        #expect(!SourceSwitchMatching.matches(candidate, filter: "起点"))
    }

    @Test func groupScopeAndSearchAllFallback() {
        var first = BookSource(bookSourceUrl: "a", bookSourceName: "A")
        first.bookSourceGroup = "精品"
        first.searchUrl = "/s"
        var second = BookSource(bookSourceUrl: "b", bookSourceName: "B")
        second.bookSourceGroup = "备用"
        second.searchUrl = "/s"
        var disabled = BookSource(bookSourceUrl: "c", bookSourceName: "C")
        disabled.bookSourceGroup = "精品"
        disabled.searchUrl = "/s"
        disabled.enabled = false
        let all = [first, second, disabled]
        let scopedIDs = SourceSwitchMatching.sources(all, inGroup: "精品").map(\.id)
        let everyID = SourceSwitchMatching.sources(all, inGroup: "").map(\.id)
        #expect(scopedIDs == ["a", "c"])
        #expect(everyID == ["a", "b", "c"])
        #expect(SourceSwitchMatching.searchableCount(all, inGroup: "精品", excludingOrigin: "x") == 1)
        #expect(SourceSwitchMatching.searchableCount(all, inGroup: "精品", excludingOrigin: "a") == 0)
        #expect(SourceSwitchMatching.offersSearchAll(group: "精品", finished: true, candidateCount: 0))
        #expect(!SourceSwitchMatching.offersSearchAll(group: "", finished: true, candidateCount: 0))
        #expect(!SourceSwitchMatching.offersSearchAll(group: "精品", finished: false, candidateCount: 0))
        #expect(!SourceSwitchMatching.offersSearchAll(group: "精品", finished: true, candidateCount: 2))
    }

    @Test func optionsPersistInDefaults() throws {
        let suite = "switch-options-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = SourceSwitchOptions.load(from: defaults)
        #expect(initial == SourceSwitchOptions())
        #expect(SourceSwitchOptions.autoChangeEnabled(defaults))
        SourceSwitchOptions(checkAuthor: true, loadTOC: true, group: "精品").save(to: defaults)
        let loaded = SourceSwitchOptions.load(from: defaults)
        #expect(loaded == SourceSwitchOptions(checkAuthor: true, loadTOC: true, group: "精品"))
        defaults.set(false, forKey: SourceSwitchOptions.autoChangeKey)
        #expect(!SourceSwitchOptions.autoChangeEnabled(defaults))
    }

    @Test func automaticChangeHonoursAuthorCheckAndExcludedSources() async {
        var current = Book(bookUrl: "old-book", name: "书", author: "林舟", origin: "gone")
        current.durChapterTitle = "有效目录"
        let wrongAuthor = SearchBook(bookURL: "valid-book", origin: "valid", originName: "好源", type: 0, name: "书", author: "别人")
        let search = StubSwitchSearch(report: .init(books: [], outcomes: [
            .init(sourceID: "valid", books: [wrongAuthor], diagnostics: [])
        ]))
        let loader = CandidateAwareSwitchLoader()
        let service = BookSourceSwitchService(searcher: search, detailLoader: loader, chapterLoader: loader,
                                              contentLoader: SwitchContentLoader(),
                                              chapterRepository: InMemoryBookChapterRepository())
        var source = BookSource(bookSourceUrl: "valid", bookSourceName: "好源")
        source.searchUrl = "/search"

        let strict = await service.firstAvailableSource(for: current, sources: [source], checkAuthor: true)
        #expect(strict?.source.id == nil)
        let excluded = await service.firstAvailableSource(for: current, sources: [source], excludingSourceIDs: ["valid"])
        #expect(excluded?.source.id == nil)
        let loose = await service.firstAvailableSource(for: current, sources: [source])
        #expect(loose?.source.id == "valid")
        // 按章节名找回阅读位置。
        let title = loose?.report.book.durChapterTitle
        #expect(title == "有效目录")
        #expect(loose?.report.exactChapterMatch == true)
    }

    @Test func preloadedDirectoryIsUsedWithoutFetchingAgain() async throws {
        let preloadedChapter = BookChapter(url: "pre", title: "预载目录", bookUrl: "new", index: 0)
        let preloaded = PreloadedSourceTOC(book: Book(bookUrl: "new", name: "书", origin: "new"), chapters: [preloadedChapter])
        // 载入器只会返回空目录：用了预载目录才能换源成功。
        let loader = StubSwitchLoader(chapters: [])
        let service = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader, contentLoader: SwitchContentLoader(),
                                              chapterRepository: InMemoryBookChapterRepository())
        let report = try #require(await service.prepareSwitch(
            current: Book(bookUrl: "old", name: "书", origin: "old"),
            candidate: SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书"),
            source: BookSource(bookSourceUrl: "new", bookSourceName: "新源"),
            preloaded: preloaded
        ))
        let titles = report.chapters.map(\.title)
        #expect(titles == ["预载目录"])
        #expect(preloaded.readableCount == 1)
        #expect(preloaded.latestChapterTitle == "预载目录")
    }

    @Test func cacheRequestComputesRangeFromCurrentOrFirstChapter() {
        var volume = BookChapter(url: "v", title: "卷一", bookUrl: "b", index: 0)
        volume.isVolume = true
        let chapters = [volume] + (1...200).map { BookChapter(url: "c\($0)", title: "第\($0)章", bookUrl: "b", index: $0) }
        let fromCurrent = ChapterCacheRequest(start: .currentChapter, count: .chapters(50)).jobs(chapters: chapters, currentIndex: 10)
        let firstURL = fromCurrent.first?.chapter.url
        let lastURL = fromCurrent.last?.chapter.url
        #expect(fromCurrent.count == 50)
        #expect(firstURL == "c10")
        #expect(lastURL == "c59")
        let fromFirst = ChapterCacheRequest(start: .firstChapter, count: .chapters(100)).jobs(chapters: chapters, currentIndex: 150)
        let firstOfFirst = fromFirst.first?.chapter.url
        #expect(fromFirst.count == 100)
        #expect(firstOfFirst == "c1")
        let remaining = ChapterCacheRequest(start: .currentChapter, count: .allRemaining).jobs(chapters: chapters, currentIndex: 190)
        #expect(remaining.count == 11)
        let clamped = ChapterCacheRequest(start: .currentChapter, count: .chapters(50)).startIndex(currentIndex: 999, chapterCount: chapters.count)
        #expect(clamped == 200)
        let retry = ChapterCacheRequest.retryJobs(chapters: chapters, failedURLs: ["c3", "c1", "missing"])
        let retryURLs = retry.map(\.chapter.url)
        #expect(retryURLs == ["c1", "c3"])
        let nextOfFirst = retry.first?.nextChapterURL
        #expect(nextOfFirst == "c2")
        #expect(ChapterCacheRequest.retryJobs(chapters: chapters, failedURLs: []).isEmpty)
    }
}

private struct SwitchContentLoader: ChapterContentLoading {
    var body = "验证后的正文"
    var diagnostics: [RuleDiagnostic] = []
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        .init(content: source.id == "broken-body" ? "" : body, diagnostics: diagnostics)
    }
}

private actor RecordingSwitchContentLoader: ChapterContentLoading {
    var chapterURL: String?
    var nextURL: String?
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        chapterURL = chapter.url
        nextURL = nextChapterURL
        return .init(content: "验证后的正文")
    }
}

private struct StreamingSwitchSearch: BookSourceSearching {
    let stream: AsyncStream<SourceSearchOutcome>
    func search(keyword: String, page: Int, sources: [BookSource]) async -> BookSearchReport {
        .init(books: [], outcomes: [])
    }
    func searchStream(keyword: String, sources: [BookSource]) -> AsyncStream<SourceSearchOutcome> { stream }
}

private struct StubSwitchSearch: BookSourceSearching {
    let report: BookSearchReport
    func search(keyword: String, page: Int, sources: [BookSource]) async -> BookSearchReport { report }
}

private struct StubSwitchLoader: BookDetailLoading, ChapterListLoading {
    let chapters: [BookChapter]
    var diagnostics: [RuleDiagnostic] = []
    func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        .init(book: Book(bookUrl: searchBook.bookURL, name: searchBook.name, author: searchBook.author, origin: source.bookSourceUrl))
    }
    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        .init(chapters: chapters, diagnostics: diagnostics)
    }
}

private struct CandidateAwareSwitchLoader: BookDetailLoading, ChapterListLoading {
    func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        .init(book: Book(bookUrl: searchBook.bookURL, name: searchBook.name, origin: source.bookSourceUrl))
    }

    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        guard source.bookSourceUrl == "valid" else { return .init(chapters: []) }
        return .init(chapters: [BookChapter(url: "chapter", title: "有效目录", bookUrl: book.bookUrl, index: 0)])
    }
}

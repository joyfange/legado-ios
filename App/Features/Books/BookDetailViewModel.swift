import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

@MainActor
final class BookDetailViewModel: ObservableObject {
    enum State: Equatable { case idle, loading, findingSource, ready, failed }

    @Published private(set) var state: State = .idle
    @Published private(set) var book: Book
    @Published private(set) var chapters: [BookChapter] = []
    @Published private(set) var diagnostics: [RuleDiagnostic] = []
    @Published private(set) var isCaching = false
    @Published private(set) var cacheCompleted = 0
    @Published private(set) var cacheTotal = 0
    /// 这一轮缓存里没取到的章节（地址）；「重试失败章节」只重新取这些。
    @Published private(set) var cacheFailedURLs: Set<String> = []

    @Published private(set) var source: BookSource
    private var searchBook: SearchBook?
    private let service: NetworkBookService
    private let updateCoordinator: BookUpdateCoordinator
    private let contentCoordinator: ChapterContentCoordinator
    private let sourceSwitchService: BookSourceSwitchService
    private var cacheTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    /// 目录读不出来时自动去别的书源找（书籍详情默认开；阅读页里刷新目录 / 从阅读页打开的详情关掉，
    /// 换源只由阅读页自己做，免得详情悄悄换了书源而阅读页还在用旧的）。
    private let allowsAutoSourceFallback: Bool

    init(
        searchBook: SearchBook,
        source: BookSource,
        service: NetworkBookService = .init(),
        chapterRepository: any BookChapterRepository = AppBookChapterRepository.live()
    ) {
        allowsAutoSourceFallback = true
        self.searchBook = searchBook
        self.source = source
        self.service = service
        let chapters = chapterRepository
        updateCoordinator = BookUpdateCoordinator(repository: chapters, loader: service)
        contentCoordinator = ChapterContentCoordinator(loader: service)
        sourceSwitchService = BookSourceSwitchService(
            detailLoader: service,
            chapterLoader: service,
            contentLoader: service,
            chapterRepository: chapters
        )
        var book = Book(
            bookUrl: searchBook.bookURL,
            name: searchBook.name,
            author: searchBook.author,
            origin: source.bookSourceUrl
        )
        book.originName = source.bookSourceName
        book.coverUrl = searchBook.coverURL
        book.intro = searchBook.intro
        book.kind = searchBook.kind
        self.book = book
    }

    init(book: Book, source: BookSource, service: NetworkBookService = .init(), allowsAutoSourceFallback: Bool = true) {
        self.allowsAutoSourceFallback = allowsAutoSourceFallback
        searchBook = nil
        self.book = book
        self.source = source
        self.service = service
        let chapters = AppBookChapterRepository.live()
        updateCoordinator = BookUpdateCoordinator(repository: chapters, loader: service)
        contentCoordinator = ChapterContentCoordinator(loader: service)
        sourceSwitchService = BookSourceSwitchService(
            detailLoader: service,
            chapterLoader: service,
            contentLoader: service,
            chapterRepository: chapters
        )
    }

    init(demoBook: Book, source: BookSource, chapters: [BookChapter]) {
        allowsAutoSourceFallback = false
        searchBook = nil
        book = demoBook
        self.source = source
        service = .init()
        updateCoordinator = .init()
        contentCoordinator = .init()
        sourceSwitchService = .init()
        self.chapters = chapters
        state = .ready
        isCaching = true
        cacheCompleted = 2
        cacheTotal = chapters.filter { !$0.isVolume }.count
    }

    /// 加载放在模型自己的任务里：页面因隐藏底栏、转场等原因被系统重新出现时，
    /// 视图的 `.task` 会被取消再重跑；以前取消后状态停在「加载中」，第二次又因不是 idle 直接返回，
    /// 目录一直转圈、简介也不出来。现在重跑的 `.task` 只是等同一个加载任务完成。
    func load(sources: [BookSource] = []) async {
        if let loadTask {
            await loadTask.value
            return
        }
        guard state == .idle else { return }
        state = .loading
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performLoad(sources: sources)
        }
        loadTask = task
        await task.value
        if loadTask == task { loadTask = nil }
    }

    private func performLoad(sources: [BookSource]) async {
        if searchBook == nil {
            let stored = await updateCoordinator.storedChapters(bookURL: book.bookUrl)
            if !stored.isEmpty {
                chapters = stored
                state = .ready
            }
        }
        if let searchBook {
            // 上次打开过这本书：先把存下的简介和目录摆出来，页面马上可用，再在后台向书源刷新。
            if let cached = BookDetailDiskCache.read(bookURL: book.bookUrl, origin: source.bookSourceUrl) {
                apply(cached)
            }
            let stored = await updateCoordinator.storedChapters(bookURL: book.bookUrl)
            if !stored.isEmpty, chapters.isEmpty {
                chapters = stored
                state = .ready
            }
            // 搜索结果已带目录地址（且不是详情页）时，与详情并行先把目录第一页取回来；
            // 解析仍在详情完成后进行（要用详情给出的变量与书籍信息），结果与串行完全一致。
            let speculativeTOC = searchBook.tocURL.trimmingCharacters(in: .whitespacesAndNewlines)
            var prefetchTask: Task<PrefetchedPage?, Never>?
            if !speculativeTOC.isEmpty, speculativeTOC != searchBook.bookURL {
                let service = self.service
                let currentBook = self.book
                let currentSource = self.source
                prefetchTask = Task {
                    await service.prefetchPage(speculativeTOC, book: currentBook, source: currentSource)
                }
            }
            let detail = await service.loadDetail(searchBook: searchBook, source: source)
            if let page = detail.detailPage { reusablePages.append(page) }
            if let prefetchTask {
                if detail.book.tocUrl == speculativeTOC || detail.book.tocUrl.isEmpty {
                    if let page = await prefetchTask.value { reusablePages.append(page) }
                } else {
                    prefetchTask.cancel()
                }
            }
            let details = detail.book
            book.name = details.name
            book.author = details.author
            book.originName = details.originName
            if !details.tocUrl.isEmpty { book.tocUrl = details.tocUrl }
            book.type = details.type
            book.kind = details.kind ?? book.kind
            book.coverUrl = details.coverUrl ?? book.coverUrl
            book.intro = details.intro ?? book.intro
            book.charset = details.charset ?? book.charset
            book.wordCount = details.wordCount ?? book.wordCount
            book.latestChapterTitle = details.latestChapterTitle ?? book.latestChapterTitle
            book.originOrder = details.originOrder
            book.variable = details.variable ?? book.variable
            diagnostics += detail.diagnostics
            if !detail.diagnostics.contains(where: { $0.severity == .error }) {
                BookDetailDiskCache.write(book)
            }
        }
        // 多页目录：第一页解析完先显示出来（最终目录到了再整体替换）。
        let options = ChapterListLoadOptions(
            firstPages: reusablePages,
            onFirstPage: { [weak self] provisional in
                await self?.showProvisionalChapters(provisional)
            }
        )
        reusablePages = []
        var toc = await updateCoordinator.refresh(book: book, source: source, options: options)
        if toc.chapters.isEmpty && chapters.isEmpty && Self.shouldRetryEmptyTOC(toc.diagnostics, source: source, tocURL: book.tocUrl) {
            // 首次请求常因游客令牌刚下发、接口偶发超时而为空；先在原书源重试一次，
            // 仍为空再自动换源，避免一闪“当前源不可用”。
            // 纯静态规则（无 JS）且页面已取回、只是没解析到章节时结果是确定的，不再等待重试。
            try? await Task.sleep(nanoseconds: 800_000_000)
            diagnostics += toc.diagnostics
            toc = await updateCoordinator.refresh(book: toc.book, source: source)
        }
        if !toc.chapters.isEmpty { chapters = toc.chapters }
        diagnostics += toc.diagnostics
        book = toc.book
        if !chapters.isEmpty {
            state = .ready
            return
        }

        guard allowsAutoSourceFallback else {
            state = .failed
            return
        }
        state = .findingSource
        if let available = await sourceSwitchService.firstAvailableSource(for: book, sources: sources) {
            applySourceSwitch(available.report, source: available.source)
        } else {
            state = .failed
        }
    }

    /// 本次加载里已经取回、可以给目录复用的页面（详情页 / 并行预取的目录第一页）。
    private var reusablePages: [PrefetchedPage] = []

    private func showProvisionalChapters(_ provisional: [BookChapter]) {
        guard chapters.isEmpty, !provisional.isEmpty else { return }
        chapters = provisional
        state = .ready
    }

    /// 目录为空时是否值得原地重试一次：有请求失败（超时、网络错误）或书源用到脚本 / 登录（游客令牌）时重试；
    /// 缺少目录规则，或纯静态规则下页面都取回了只是没解析到章节，重试结果不会变，直接进入换源。
    nonisolated static func shouldRetryEmptyTOC(_ diagnostics: [RuleDiagnostic], source: BookSource, tocURL: String) -> Bool {
        if diagnostics.contains(where: { $0.code == "toc.configuration" }) { return false }
        let requestFailed = diagnostics.contains { $0.code != "toc.empty" && $0.severity == .error }
        if requestFailed { return true }
        let toc = source.ruleToc
        let texts: [String?] = [tocURL, toc?.chapterList, toc?.chapterName, toc?.chapterUrl, toc?.nextTocUrl, toc?.isVolume,
                     toc?.isVip, toc?.isPay, toc?.updateTime, toc?.preUpdateJs, toc?.formatJs,
                     source.ruleBookInfo?.tocUrl, source.ruleBookInfo?.`init`, source.header, source.loginUrl,
                     source.loginCheckJs, source.jsLib]
        let usesScript = texts.contains { text in
            guard let text = text?.lowercased(), !text.isEmpty else { return false }
            return text.contains("js") || text.contains("{{") || text.contains("java") || text.contains("@put") || text.contains("@get")
        }
        return usesScript
    }

    private func apply(_ cached: Book) {
        if !cached.name.isEmpty { book.name = cached.name }
        if !cached.author.isEmpty { book.author = cached.author }
        if !cached.tocUrl.isEmpty { book.tocUrl = cached.tocUrl }
        book.type = cached.type
        book.kind = cached.kind ?? book.kind
        book.coverUrl = cached.coverUrl ?? book.coverUrl
        book.intro = cached.intro ?? book.intro
        book.charset = cached.charset ?? book.charset
        book.wordCount = cached.wordCount ?? book.wordCount
        book.latestChapterTitle = cached.latestChapterTitle ?? book.latestChapterTitle
        book.variable = cached.variable ?? book.variable
    }

    func cacheNextTen() { startCaching(limit: 10) }

    func cacheRemaining() { startCaching(limit: nil) }

    func cancelCaching() {
        cacheTask?.cancel()
        cacheTask = nil
        isCaching = false
    }

    func applySourceSwitch(_ report: BookSourceSwitchReport, source: BookSource) {
        cancelCaching()
        searchBook = nil
        book = report.book
        chapters = report.chapters
        diagnostics = report.diagnostics
        self.source = source
        state = .ready
    }

    func toggleCanUpdate() { book.canUpdate.toggle() }

    func restoreLibraryBook(from stored: Book, sources: [BookSource] = []) {
        guard state == .idle, stored.bookUrl == book.bookUrl else { return }
        if stored.origin != source.id,
           let resolved = sources.first(where: { $0.id == stored.origin }) {
            source = resolved
            searchBook = nil
        }
        book = stored
        book.origin = source.id
        book.originName = source.bookSourceName
    }

    func restoreSourceAfterReading(from books: [Book], sources: [BookSource]) {
        guard state == .ready,
              let stored = books.first(where: { $0.bookUrl == book.bookUrl })
                ?? books.first(where: { $0.name == book.name && $0.author == book.author }),
              stored.bookUrl != book.bookUrl || stored.origin != book.origin,
              let source = sources.first(where: { $0.id == stored.origin }) else { return }
        book = stored
        self.source = source
        searchBook = nil
        chapters = []
        diagnostics = []
        state = .idle
    }

    func restoreUserSettings(from stored: Book) {
        guard stored.bookUrl == book.bookUrl else { return }
        book.group = stored.group
        book.order = stored.order
        book.customTag = stored.customTag
        book.customCoverUrl = stored.customCoverUrl
        book.customIntro = stored.customIntro
        book.canUpdate = stored.canUpdate
        book.readConfig = stored.readConfig
        book.syncTime = stored.syncTime
    }

    func restoreReadingProgress(from stored: Book) {
        guard stored.bookUrl == book.bookUrl, stored.durChapterTime > book.durChapterTime else { return }
        let chapterIndex = stored.durChapterTitle.flatMap { title in
            chapters.firstIndex { !$0.isVolume && $0.title == title }
        } ?? stored.durChapterIndex
        guard chapters.indices.contains(chapterIndex), !chapters[chapterIndex].isVolume else { return }
        book.durChapterIndex = chapterIndex
        book.durChapterTitle = chapters[chapterIndex].title
        book.durChapterPos = stored.durChapterPos
        book.durChapterTime = stored.durChapterTime
    }

    func refresh(sources: [BookSource] = []) async {
        loadTask?.cancel()
        loadTask = nil
        cancelCaching()
        chapters = []
        diagnostics = []
        state = .idle
        await load(sources: sources)
    }

    private func startCaching(limit: Int?) {
        let start = min(max(book.durChapterIndex, 0), max(chapters.count - 1, 0))
        startCaching(jobs: ChapterCachePlanner.plan(chapters: chapters, startIndex: start, limit: limit))
    }

    /// 阅读页已经有目录：直接用它缓存，不再向书源重取一次。
    func useLoadedChapters(_ loaded: [BookChapter]) {
        guard state == .idle || state == .failed, !loaded.isEmpty else { return }
        chapters = loaded
        state = .ready
    }

    /// 阅读页「缓存」面板：按选好的起点和章数缓存。
    func startCaching(_ request: ChapterCacheRequest, currentIndex: Int) {
        startCaching(jobs: request.jobs(chapters: chapters, currentIndex: currentIndex))
    }

    /// 只重新缓存上一轮失败的章节。
    func retryFailedCaching() { retryCaching(failedURLs: cacheFailedURLs) }

    func retryCaching(failedURLs: Set<String>) {
        startCaching(jobs: ChapterCacheRequest.retryJobs(chapters: chapters, failedURLs: failedURLs))
    }

    private func startCaching(jobs: [ChapterCacheJob]) {
        cancelCaching()
        guard !jobs.isEmpty else { return }

        isCaching = true
        cacheCompleted = 0
        cacheTotal = jobs.count
        cacheFailedURLs = []
        let coordinator = contentCoordinator
        let currentBook = book
        let currentSource = source
        cacheTask = Task { [weak self] in
            await withTaskGroup(of: (String, ChapterCacheOutcome).self) { group in
                var next = 0
                func enqueue() {
                    guard next < jobs.count else { return }
                    let job = jobs[next]
                    next += 1
                    group.addTask {
                        guard !Task.isCancelled else { return (job.chapter.url, .cancelled) }
                        let outcome = await coordinator.cacheChapter(
                            book: currentBook,
                            chapter: job.chapter,
                            source: currentSource,
                            nextChapterURL: job.nextChapterURL
                        )
                        return (job.chapter.url, outcome)
                    }
                }
                for _ in 0..<min(3, jobs.count) { enqueue() }
                while let finished = await group.next() {
                    let (url, outcome) = finished
                    guard !Task.isCancelled else {
                        group.cancelAll()
                        break
                    }
                    self?.cacheCompleted += 1
                    if outcome == .failed { self?.cacheFailedURLs.insert(url) }
                    enqueue()
                }
            }
            guard !Task.isCancelled else { return }
            self?.isCaching = false
            self?.cacheTask = nil
        }
    }
}


/// 书籍详情（简介、目录地址等）的磁盘缓存：从发现页、搜索结果再次点进同一本书时秒开。
enum BookDetailDiskCache {
    private static let directory: URL = {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/BookDetail", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static func file(_ bookURL: String, _ origin: String) -> URL {
        let key = origin + "\u{1F}" + bookURL
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return directory.appendingPathComponent(String(hash, radix: 16) + "-" + String(key.utf8.count) + ".json")
    }

    static func read(bookURL: String, origin: String, maxAge: TimeInterval = 7 * 86_400) -> Book? {
        let url = file(bookURL, origin)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < maxAge,
              let data = try? Data(contentsOf: url),
              let book = try? JSONDecoder().decode(Book.self, from: data),
              book.bookUrl == bookURL else { return nil }
        return book
    }

    static func write(_ book: Book) {
        let url = file(book.bookUrl, book.origin)
        DispatchQueue.global(qos: .utility).async {
            guard let data = try? JSONEncoder().encode(book) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

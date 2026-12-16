import Foundation

public protocol BookSourceSearching: Sendable {
    func search(keyword: String, page: Int, sources: [BookSource]) async -> BookSearchReport
    func searchStream(keyword: String, sources: [BookSource]) -> AsyncStream<SourceSearchOutcome>
}

extension BookSourceSearching {
    public func searchStream(keyword: String, sources: [BookSource]) -> AsyncStream<SourceSearchOutcome> {
        AsyncStream { continuation in
            let task = Task {
                let report = await search(keyword: keyword, page: 1, sources: sources)
                for outcome in report.outcomes {
                    guard !Task.isCancelled else { break }
                    continuation.yield(outcome)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension BookSearchService: BookSourceSearching {
    public func searchStream(keyword: String, sources: [BookSource]) -> AsyncStream<SourceSearchOutcome> {
        searchOutcomes(keyword: keyword, sources: sources)
    }
}

public protocol BookDetailLoading: Sendable {
    func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport
}

extension NetworkBookService: BookDetailLoading {}

public struct BookSourceCandidate: Identifiable, Sendable, Equatable {
    public var book: SearchBook
    public var score: Int
    /// 这个书源搜索用了多少毫秒（换源页显示）；不知道时为 nil。
    public var respondMs: Int?
    public var id: String { book.origin + "|" + book.bookURL }

    public init(book: SearchBook, score: Int, respondMs: Int? = nil) {
        self.book = book
        self.score = score
        self.respondMs = respondMs
    }
}

/// 换源搜索进度：已找到的候选、已搜完几个书源、一共要搜几个。
public struct BookSourceSearchProgress: Sendable, Equatable {
    public var candidates: [BookSourceCandidate]
    public var searched: Int
    public var total: Int

    public init(candidates: [BookSourceCandidate], searched: Int, total: Int) {
        self.candidates = candidates
        self.searched = searched
        self.total = total
    }
}

/// 换源时预先载入的目录（「载入目录」开关打开时，搜到候选就先取它的详情和目录；选中时不再重取）。
public struct PreloadedSourceTOC: Sendable {
    public var book: Book
    public var chapters: [BookChapter]
    public var diagnostics: [RuleDiagnostic]

    public init(book: Book, chapters: [BookChapter], diagnostics: [RuleDiagnostic] = []) {
        self.book = book
        self.chapters = chapters
        self.diagnostics = diagnostics
    }

    public var latestChapterTitle: String? { chapters.last(where: { !$0.isVolume })?.title }
    public var readableCount: Int { chapters.reduce(0) { $0 + ($1.isVolume ? 0 : 1) } }
}

/// 换源页的选项（与 Legado / 参考应用同名设置，存在 UserDefaults）。
public struct SourceSwitchOptions: Sendable, Equatable {
    public static let checkAuthorKey = "changeSourceCheckAuthor"
    public static let loadTOCKey = "changeSourceLoadToc"
    public static let groupKey = "changeSourceGroup"
    /// 自动换源总开关（参考应用默认打开）。
    public static let autoChangeKey = "autoChangeSource"

    /// 校验作者：只留作者一致的结果（默认关，和 Legado 一样只看书名）。
    public var checkAuthor: Bool
    /// 载入目录：搜到候选就先取目录，显示章数和最新章节，选中时直接用（默认关：每个书源多一次请求）。
    public var loadTOC: Bool
    /// 按分组搜索：空字符串表示全部书源。
    public var group: String

    public init(checkAuthor: Bool = false, loadTOC: Bool = false, group: String = "") {
        self.checkAuthor = checkAuthor
        self.loadTOC = loadTOC
        self.group = group
    }

    public static func load(from defaults: UserDefaults = .standard) -> SourceSwitchOptions {
        .init(
            checkAuthor: defaults.object(forKey: checkAuthorKey) as? Bool ?? false,
            loadTOC: defaults.object(forKey: loadTOCKey) as? Bool ?? false,
            group: defaults.string(forKey: groupKey) ?? ""
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(checkAuthor, forKey: Self.checkAuthorKey)
        defaults.set(loadTOC, forKey: Self.loadTOCKey)
        defaults.set(group, forKey: Self.groupKey)
    }

    public static func autoChangeEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: autoChangeKey) as? Bool ?? true
    }
}

/// 换源页的纯逻辑：作者校验、结果筛选、分组范围。
public enum SourceSwitchMatching {
    public static func normalize(_ value: String) -> String {
        String(value.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0)
        }).lowercased()
    }

    public static func normalizeAuthor(_ value: String) -> String {
        normalize(value.replacingOccurrences(of: "作者", with: "").replacingOccurrences(of: "著", with: ""))
    }

    /// 校验作者：书本身没有作者时不拦；候选没写作者时不算一致；去掉「作者：」「著」和标点后相同或互相包含算一致。
    public static func authorMatches(_ candidateAuthor: String, bookAuthor: String) -> Bool {
        let expected = normalizeAuthor(bookAuthor)
        guard !expected.isEmpty else { return true }
        let actual = normalizeAuthor(candidateAuthor)
        guard !actual.isEmpty else { return false }
        return actual == expected || actual.contains(expected) || expected.contains(actual)
    }

    /// 换源结果筛选：书源名或最新章节包含关键字（不分大小写）；关键字为空时全部保留。
    public static func matches(_ candidate: BookSourceCandidate, filter: String) -> Bool {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        if candidate.book.originName.localizedCaseInsensitiveContains(query) { return true }
        return candidate.book.latestChapterTitle?.localizedCaseInsensitiveContains(query) ?? false
    }

    /// 按分组搜索时参与的书源；分组为空表示全部。
    public static func sources(_ sources: [BookSource], inGroup group: String) -> [BookSource] {
        let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sources }
        return sources.filter { $0.hasGroup(trimmed) }
    }

    /// 分组里能用来搜索的书源（启用、有搜索地址、不是当前书源）有几个。
    public static func searchableCount(_ sources: [BookSource], inGroup group: String, excludingOrigin origin: String) -> Int {
        Self.sources(sources, inGroup: group).filter {
            $0.enabled && $0.bookSourceUrl != origin && $0.searchUrl?.isEmpty == false
        }.count
    }

    /// 按分组搜完（或分组里根本没有可搜的书源）却一个结果都没有：提示「搜索全部」。
    public static func offersSearchAll(group: String, finished: Bool, candidateCount: Int) -> Bool {
        !group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && finished && candidateCount == 0
    }
}

public struct BookSourceSwitchReport: Sendable {
    public var book: Book
    public var chapters: [BookChapter]
    public var diagnostics: [RuleDiagnostic]
    public var exactChapterMatch: Bool
    public var verifiedContent: ChapterContentReport?

    public init(book: Book, chapters: [BookChapter], diagnostics: [RuleDiagnostic] = [], exactChapterMatch: Bool, verifiedContent: ChapterContentReport? = nil) {
        self.book = book
        self.chapters = chapters
        self.diagnostics = diagnostics
        self.exactChapterMatch = exactChapterMatch
        self.verifiedContent = verifiedContent
    }
}

public struct AvailableBookSource: Sendable {
    public var report: BookSourceSwitchReport
    public var source: BookSource

    public init(report: BookSourceSwitchReport, source: BookSource) {
        self.report = report
        self.source = source
    }
}

public struct BookSourceProgressMapper: Sendable {
    public init() {}

    public func migrate(current: Book, replacement: Book, chapters: [BookChapter], now: Int64) -> BookSourceSwitchReport {
        var migrated = replacement
        migrated.customTag = current.customTag
        migrated.customCoverUrl = current.customCoverUrl
        migrated.customIntro = current.customIntro
        migrated.group = current.group
        migrated.order = current.order
        migrated.canUpdate = current.canUpdate
        migrated.readConfig = current.readConfig
        migrated.syncTime = current.syncTime
        migrated.lastCheckCount = 0
        migrated.lastCheckTime = now
        migrated.latestChapterTime = now
        migrated.totalChapterNum = chapters.count
        migrated.latestChapterTitle = chapters.last(where: { !$0.isVolume })?.title ?? chapters.last?.title

        let oldTitle = current.durChapterTitle ?? ""
        let normalizedOldTitle = normalize(oldTitle)
        let exactIndex = chapters.firstIndex { chapter in
            chapter.title == oldTitle || (!normalizedOldTitle.isEmpty && normalize(chapter.title) == normalizedOldTitle)
        }
        let resolvedIndex: Int
        if let exactIndex {
            resolvedIndex = exactIndex
            migrated.durChapterPos = current.durChapterPos
        } else if !chapters.isEmpty {
            let denominator = max(current.totalChapterNum - 1, 1)
            let progress = min(max(Double(current.durChapterIndex) / Double(denominator), 0), 1)
            resolvedIndex = min(Int((progress * Double(max(chapters.count - 1, 0))).rounded()), chapters.count - 1)
            migrated.durChapterPos = 0
        } else {
            resolvedIndex = 0
            migrated.durChapterPos = 0
        }
        migrated.durChapterIndex = resolvedIndex
        migrated.durChapterTitle = chapters.indices.contains(resolvedIndex) ? chapters[resolvedIndex].title : nil
        migrated.durChapterTime = current.durChapterTime
        return .init(book: migrated, chapters: chapters, exactChapterMatch: exactIndex != nil)
    }

    private func normalize(_ value: String) -> String {
        String(value.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0)
        }).lowercased()
    }
}

public actor BookSourceSwitchService {
    private let searcher: any BookSourceSearching
    private let detailLoader: any BookDetailLoading
    private let chapterLoader: any ChapterListLoading
    private let contentLoader: any ChapterContentLoading
    private let chapterRepository: any BookChapterRepository
    private let mapper: BookSourceProgressMapper

    public init(
        searcher: any BookSourceSearching = BookSearchService(),
        detailLoader: any BookDetailLoading = NetworkBookService(),
        chapterLoader: any ChapterListLoading = NetworkBookService(),
        contentLoader: any ChapterContentLoading = NetworkBookService(),
        chapterRepository: any BookChapterRepository = FileBookChapterRepository.live(),
        mapper: BookSourceProgressMapper = .init()
    ) {
        self.searcher = searcher
        self.detailLoader = detailLoader
        self.chapterLoader = chapterLoader
        self.contentLoader = contentLoader
        self.chapterRepository = chapterRepository
        self.mapper = mapper
    }

    public func candidates(for book: Book, sources: [BookSource], checkAuthor: Bool = false) async -> [BookSourceCandidate] {
        var result: [BookSourceCandidate] = []
        for await update in candidateUpdates(for: book, sources: sources, checkAuthor: checkAuthor) {
            guard !Task.isCancelled else { return result }
            result = update
        }
        return result
    }

    public func candidateUpdates(
        for book: Book,
        sources: [BookSource],
        checkAuthor: Bool = false
    ) -> AsyncStream<[BookSourceCandidate]> {
        let progress = candidateProgress(for: book, sources: sources, checkAuthor: checkAuthor)
        return AsyncStream { continuation in
            let task = Task {
                for await update in progress {
                    guard !Task.isCancelled else { break }
                    // 第一条是「还没搜完任何书源」的起始进度，只给需要进度的换源页用。
                    guard update.searched > 0 else { continue }
                    continuation.yield(update.candidates)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 换源搜索：每搜完一个书源报告一次进度（已找到的候选按匹配程度排好）。
    public func candidateProgress(
        for book: Book,
        sources: [BookSource],
        checkAuthor: Bool = false
    ) -> AsyncStream<BookSourceSearchProgress> {
        let eligible = sources.enumerated()
            .filter { $0.element.enabled && $0.element.bookSourceUrl != book.origin && $0.element.searchUrl?.isEmpty == false }
            .sorted {
                if $0.element.customOrder != $1.element.customOrder { return $0.element.customOrder < $1.element.customOrder }
                return $0.offset < $1.offset
            }
            .map(\.element)
        guard !eligible.isEmpty else { return AsyncStream { $0.finish() } }
        let eligibleIDs = Set(eligible.map(\.id))
        let total = eligibleIDs.count
        let searcher = self.searcher
        return AsyncStream { continuation in
            continuation.yield(.init(candidates: [], searched: 0, total: total))
            let task = Task {
                var found: [String: SearchBook] = [:]
                var timings: [String: Int] = [:]
                var searched = Set<String>()
                for await outcome in searcher.searchStream(keyword: book.name, sources: eligible) {
                    guard !Task.isCancelled else { break }
                    if eligibleIDs.contains(outcome.sourceID) { searched.insert(outcome.sourceID) }
                    if let elapsed = outcome.elapsedMs { timings[outcome.sourceID] = elapsed }
                    for candidate in outcome.books where eligibleIDs.contains(candidate.origin) {
                        found[BookSourceCandidate(book: candidate, score: 0).id] = candidate
                    }
                    let ranked = Self.ranked(Array(found.values), for: book, checkAuthor: checkAuthor, timings: timings)
                    continuation.yield(.init(candidates: ranked, searched: min(max(searched.count, 1), total), total: total))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    nonisolated static func ranked(
        _ books: [SearchBook],
        for book: Book,
        checkAuthor: Bool = false,
        timings: [String: Int] = [:]
    ) -> [BookSourceCandidate] {
        let normalizedName = SourceSwitchMatching.normalize(book.name)
        let normalizedAuthor = SourceSwitchMatching.normalizeAuthor(book.author)
        return books.compactMap { candidate in
            guard SourceSwitchMatching.normalize(candidate.name) == normalizedName else { return nil }
            if checkAuthor, !SourceSwitchMatching.authorMatches(candidate.author, bookAuthor: book.author) { return nil }
            let author = SourceSwitchMatching.normalizeAuthor(candidate.author)
            var score = 100
            if !normalizedAuthor.isEmpty && author == normalizedAuthor { score += 80 }
            if candidate.latestChapterTitle?.isEmpty == false { score += 10 }
            score -= max(candidate.originOrder, 0)
            return BookSourceCandidate(book: candidate, score: score, respondMs: timings[candidate.origin])
        }
        .sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.book.originName.localizedStandardCompare($1.book.originName) == .orderedAscending
        }
    }

    /// 「载入目录」：先取候选的详情和目录（不验证正文、不保存）。目录为空或出错时返回 nil。
    public func preloadTOC(candidate: SearchBook, source: BookSource) async -> PreloadedSourceTOC? {
        guard !Task.isCancelled else { return nil }
        let detail = await detailLoader.loadDetail(searchBook: candidate, source: source)
        guard !Task.isCancelled else { return nil }
        let toc = await chapterLoader.loadChapters(book: detail.book, source: source, maxPages: 20)
        guard !Task.isCancelled, toc.chapters.contains(where: { !$0.isVolume }),
              !toc.diagnostics.contains(where: { $0.severity == .error }) else { return nil }
        return .init(book: detail.book, chapters: toc.chapters, diagnostics: detail.diagnostics + toc.diagnostics)
    }

    public func prepareSwitch(
        current: Book,
        candidate: SearchBook,
        source: BookSource,
        now: Int64? = nil,
        preloaded: PreloadedSourceTOC? = nil
    ) async -> BookSourceSwitchReport? {
        guard !Task.isCancelled else { return nil }
        let loadedTOC: PreloadedSourceTOC
        if let preloaded, preloaded.chapters.contains(where: { !$0.isVolume }) {
            loadedTOC = preloaded
        } else if let fetched = await preloadTOC(candidate: candidate, source: source) {
            loadedTOC = fetched
        } else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        var result = mapper.migrate(
            current: current,
            replacement: loadedTOC.book,
            chapters: loadedTOC.chapters,
            now: now ?? Int64(Date().timeIntervalSince1970 * 1_000)
        )
        result.diagnostics = loadedTOC.diagnostics
        let readableIndex = result.chapters.indices.dropFirst(result.book.durChapterIndex)
            .first(where: { !result.chapters[$0].isVolume })
            ?? result.chapters.indices.last(where: { !result.chapters[$0].isVolume })
        guard let readableIndex else { return nil }
        if readableIndex != result.book.durChapterIndex {
            result.book.durChapterIndex = readableIndex
            result.book.durChapterTitle = result.chapters[readableIndex].title
            result.book.durChapterPos = 0
        }
        let chapter = result.chapters[readableIndex]
        let nextURL = result.chapters.dropFirst(readableIndex + 1).first(where: { !$0.isVolume })?.url
        let content = await contentLoader.loadContent(
            book: result.book, chapter: chapter, source: source,
            nextChapterURL: nextURL, maxPages: 20
        )
        guard !Task.isCancelled,
              !content.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !content.diagnostics.contains(where: { $0.severity == .error }) else { return nil }
        result.verifiedContent = content
        result.diagnostics += content.diagnostics
        do {
            try await chapterRepository.save(result.chapters, bookURL: result.book.bookUrl)
        } catch {
            result.diagnostics.append(.init(
                severity: .error,
                code: "source_switch.persistence",
                message: "换源目录保存失败：\(error.localizedDescription)",
                rule: result.book.bookUrl
            ))
        }
        return result
    }

    /// 自动换源：按匹配顺序逐个试，第一个能读出目录和当前章正文的书源胜出（不等慢书源搜完）。
    /// `checkAuthor` 打开时只认作者一致的同名书；`excludingSourceIDs` 里的书源不试（比如刚删掉 / 停用的）。
    public func firstAvailableSource(
        for book: Book,
        sources: [BookSource],
        checkAuthor: Bool = false,
        excludingSourceIDs: Set<String> = [],
        now: Int64? = nil
    ) async -> AvailableBookSource? {
        var tried = Set<String>()
        let usable = sources.filter { !excludingSourceIDs.contains($0.id) }
        for await update in candidateUpdates(for: book, sources: usable, checkAuthor: checkAuthor) {
            for candidate in update where tried.insert(candidate.id).inserted {
                guard !Task.isCancelled else { return nil }
                guard let source = usable.first(where: { $0.bookSourceUrl == candidate.book.origin }) else { continue }
                if let report = await prepareSwitch(
                    current: book,
                    candidate: candidate.book,
                    source: source,
                    now: now
                ) {
                    return .init(report: report, source: source)
                }
            }
        }
        return nil
    }

}

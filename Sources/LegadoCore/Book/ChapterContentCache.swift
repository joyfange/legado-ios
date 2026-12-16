import CryptoKit
import Foundation

public struct CachedChapterContent: Codable, Equatable, Sendable {
    public var bookURL: String
    public var chapterURL: String
    public var title: String?
    public var content: String
    public var supplementalContent: String?
    public var savedAt: Int64
    public var sourceID: String?
    /// 保存时书源配置（loginInfo，如段评开关）的指纹；配置改了就重新取正文。
    public var loginStamp: String?
    /// 用户在阅读器里手动编辑过的正文：不随书源配置指纹失效，否则编辑会被网络正文覆盖。
    public var isUserEdited: Bool?

    public init(
        bookURL: String,
        chapterURL: String,
        title: String? = nil,
        content: String,
        supplementalContent: String? = nil,
        savedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1_000),
        sourceID: String? = nil,
        loginStamp: String? = nil,
        isUserEdited: Bool? = nil
    ) {
        self.bookURL = bookURL
        self.chapterURL = chapterURL
        self.title = title
        self.content = content
        self.supplementalContent = supplementalContent
        self.savedAt = savedAt
        self.sourceID = sourceID
        self.loginStamp = loginStamp
        self.isUserEdited = isUserEdited
    }

    /// 带登录界面（loginUi）的书源，其正文会随配置变化（段评、神评等开关）。
    public static func loginStamp(for source: BookSource) -> String? {
        guard !(source.loginUi ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let info = BookSourceRuntimeStore.shared.get(sourceID: source.id, key: "loginInfo")
        let digest = SHA256.hash(data: Data(info.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

public enum ChapterContentCacheError: Error, LocalizedError, Equatable {
    case entryTooLarge(Int)
    case invalidEntry

    public var errorDescription: String? {
        switch self {
        case .entryTooLarge(let maximum): "章节正文超过缓存上限 \(maximum / 1_024 / 1_024) MB"
        case .invalidEntry: "章节缓存内容无效"
        }
    }
}

public actor ChapterContentCache {
    public static let maximumEntryBytes = 8 * 1_024 * 1_024
    public static let defaultMaximumTotalBytes = 256 * 1_024 * 1_024

    private let directory: URL
    private let maximumTotalBytes: Int?

    public init(directory: URL, maximumTotalBytes: Int? = nil) {
        self.directory = directory
        self.maximumTotalBytes = maximumTotalBytes.map { max($0, Self.maximumEntryBytes) }
    }

    public static func live() -> ChapterContentCache {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/Chapters", isDirectory: true)
        return ChapterContentCache(directory: base)
    }

    public func load(bookURL: String, chapterURL: String) throws -> CachedChapterContent? {
        let url = fileURL(bookURL: bookURL, chapterURL: chapterURL)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let value = try JSONDecoder().decode(CachedChapterContent.self, from: Data(contentsOf: url, options: .mappedIfSafe))
            guard value.bookURL == bookURL, value.chapterURL == chapterURL, !value.content.isEmpty else {
                try? FileManager.default.removeItem(at: url)
                throw ChapterContentCacheError.invalidEntry
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return value
        } catch let error as ChapterContentCacheError {
            throw error
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    public func save(_ entry: CachedChapterContent) throws {
        guard !entry.bookURL.isEmpty, !entry.chapterURL.isEmpty, !entry.content.isEmpty else {
            throw ChapterContentCacheError.invalidEntry
        }
        let encoder = JSONEncoder()
        let data = try encoder.encode(entry)
        guard data.count <= Self.maximumEntryBytes else {
            throw ChapterContentCacheError.entryTooLarge(Self.maximumEntryBytes)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL(bookURL: entry.bookURL, chapterURL: entry.chapterURL), options: .atomic)
        try pruneIfNeeded()
    }

    public func remove(bookURL: String) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let prefix = digest(bookURL) + "-"
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where url.lastPathComponent.hasPrefix(prefix) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func remove(bookURL: String, chapterURL: String) throws {
        let url = fileURL(bookURL: bookURL, chapterURL: chapterURL)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public func removeAll() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    public func statistics() throws -> (entries: Int, bytes: Int) {
        let files = try cacheFiles()
        return (files.count, files.reduce(0) { $0 + $1.size })
    }

    public func pruneIfNeeded() throws {
        let maximumTotalBytes = maximumTotalBytes ?? ApplicationSettingsStore.shared.settings.chapterCacheMB * 1024 * 1024
        var files = try cacheFiles().sorted { $0.modified < $1.modified }
        var total = files.reduce(0) { $0 + $1.size }
        while total > maximumTotalBytes, let oldest = files.first {
            try FileManager.default.removeItem(at: oldest.url)
            total -= oldest.size
            files.removeFirst()
        }
    }

    /// 每本书已缓存的章节数（只看文件名，不读内容）。
    public func cachedChapterCounts(bookURLs: [String]) throws -> [String: Int] {
        guard FileManager.default.fileExists(atPath: directory.path), !bookURLs.isEmpty else { return [:] }
        var byDigest: [String: String] = [:]
        for url in bookURLs { byDigest[digest(url)] = url }
        var counts: [String: Int] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".json") {
            guard let dash = name.firstIndex(of: "-") else { continue }
            if let url = byDigest[String(name[..<dash])] { counts[url, default: 0] += 1 }
        }
        return counts
    }

    /// 一本书里已缓存的章节地址（阅读页目录的「已缓存」标记；只看文件名，不读内容）。
    public func cachedChapterURLs(bookURL: String, chapterURLs: [String]) throws -> Set<String> {
        guard !bookURL.isEmpty, !chapterURLs.isEmpty,
              FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let prefix = digest(bookURL) + "-"
        var stored = Set<String>()
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
            where name.hasPrefix(prefix) && name.hasSuffix(".json") {
            stored.insert(String(name.dropFirst(prefix.count).dropLast(5)))
        }
        guard !stored.isEmpty else { return [] }
        var result = Set<String>()
        for url in chapterURLs where !url.isEmpty && stored.contains(digest(url)) {
            result.insert(url)
        }
        return result
    }

    /// 每本书的缓存章节数和占用字节（缓存管理页按书列出、单独清理）。
    public func cachedUsage(bookURLs: [String]) throws -> [String: (entries: Int, bytes: Int)] {
        var byDigest: [String: String] = [:]
        for url in bookURLs { byDigest[digest(url)] = url }
        var usage: [String: (entries: Int, bytes: Int)] = [:]
        for file in try cacheFiles() {
            let name = file.url.lastPathComponent
            guard let dash = name.firstIndex(of: "-"), let url = byDigest[String(name[..<dash])] else { continue }
            let current = usage[url] ?? (0, 0)
            usage[url] = (current.entries + 1, current.bytes + file.size)
        }
        return usage
    }

    private func cacheFiles() throws -> [(url: URL, size: Int, modified: Date)] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ).compactMap { url in
            guard url.pathExtension == "json" else { return nil }
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
    }

    private func fileURL(bookURL: String, chapterURL: String) -> URL {
        directory.appendingPathComponent("\(digest(bookURL))-\(digest(chapterURL)).json")
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public protocol ChapterContentLoading: Sendable {
    func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int
    ) async -> ChapterContentReport
}

extension NetworkBookService: ChapterContentLoading {}

public struct ChapterCacheJob: Sendable, Equatable {
    public var chapter: BookChapter
    public var nextChapterURL: String?

    public init(chapter: BookChapter, nextChapterURL: String?) {
        self.chapter = chapter
        self.nextChapterURL = nextChapterURL
    }
}

/// 缓存一章的结果。
public enum ChapterCacheOutcome: Sendable, Equatable {
    case alreadyCached
    case cached
    case failed
    case cancelled
}

/// 阅读页「缓存」面板的选择：从哪一章开始、缓存多少章。
public struct ChapterCacheRequest: Sendable, Equatable {
    public enum Start: Sendable, Equatable, Hashable { case currentChapter, firstChapter }
    public enum Count: Sendable, Equatable, Hashable {
        case chapters(Int)
        /// 起点之后的全部章节。
        case allRemaining
    }

    public var start: Start
    public var count: Count

    public init(start: Start, count: Count) {
        self.start = start
        self.count = count
    }

    public func startIndex(currentIndex: Int, chapterCount: Int) -> Int {
        guard chapterCount > 0 else { return 0 }
        switch start {
        case .firstChapter: return 0
        case .currentChapter: return min(max(currentIndex, 0), chapterCount - 1)
        }
    }

    public var limit: Int? {
        switch count {
        case .chapters(let value): return max(value, 0)
        case .allRemaining: return nil
        }
    }

    public func jobs(chapters: [BookChapter], currentIndex: Int) -> [ChapterCacheJob] {
        ChapterCachePlanner.plan(
            chapters: chapters,
            startIndex: startIndex(currentIndex: currentIndex, chapterCount: chapters.count),
            limit: limit
        )
    }

    /// 只重试失败的章节（按目录顺序）。
    public static func retryJobs(chapters: [BookChapter], failedURLs: Set<String>) -> [ChapterCacheJob] {
        guard !failedURLs.isEmpty else { return [] }
        return ChapterCachePlanner.plan(chapters: chapters, startIndex: 0).filter { failedURLs.contains($0.chapter.url) }
    }
}

public enum ChapterCachePlanner {
    public static func plan(chapters: [BookChapter], startIndex: Int, limit: Int? = nil) -> [ChapterCacheJob] {
        guard !chapters.isEmpty, limit.map({ $0 > 0 }) ?? true else { return [] }
        let start = min(max(startIndex, 0), chapters.count - 1)
        var jobs: [ChapterCacheJob] = []
        for index in chapters.indices where index >= start && !chapters[index].isVolume {
            let nextURL = chapters[(index + 1)...].first(where: { !$0.isVolume })?.url
            jobs.append(.init(chapter: chapters[index], nextChapterURL: nextURL))
            if let limit, jobs.count >= limit { break }
        }
        return jobs
    }
}

public struct CoordinatedChapterContent: Sendable {
    public var report: ChapterContentReport
    public var loadedFromCache: Bool

    public init(report: ChapterContentReport, loadedFromCache: Bool) {
        self.report = report
        self.loadedFromCache = loadedFromCache
    }
}

public actor ChapterContentCoordinator {
    private let loader: any ChapterContentLoading
    private let cache: ChapterContentCache
    /// Network loads in flight, keyed by book and chapter, so a foreground
    /// open and a prefetch of the same chapter share one request.
    /// Only requests started by a prefetch are joined by a foreground load;
    /// two foreground loads (for example after the rules changed) stay
    /// separate so the newer one always gets a fresh result.
    private var inFlight: [String: (task: Task<ChapterContentReport, Never>, isPrefetch: Bool)] = [:]
    public private(set) var networkLoadCount = 0

    public init(loader: any ChapterContentLoading = NetworkBookService(), cache: ChapterContentCache = .live()) {
        self.loader = loader
        self.cache = cache
    }

    public func load(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String? = nil,
        maxPages: Int = 20,
        forceRefresh: Bool = false
    ) async -> CoordinatedChapterContent {
        await load(book: book, chapter: chapter, source: source, nextChapterURL: nextChapterURL,
                   maxPages: maxPages, forceRefresh: forceRefresh, isPrefetch: false)
    }

    private func load(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int,
        forceRefresh: Bool,
        isPrefetch: Bool
    ) async -> CoordinatedChapterContent {
        if !forceRefresh, let cached = try? await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url),
           Self.isUsable(cached, for: source) {
            return .init(report: .init(
                title: cached.title,
                content: cached.content,
                supplementalContent: cached.supplementalContent
            ), loadedFromCache: true)
        }
        let key = "\(book.bookUrl)\u{1}\(chapter.url)\u{1}\(source.id)"
        if !forceRefresh, let running = inFlight[key], running.isPrefetch || isPrefetch {
            return .init(report: await running.task.value, loadedFromCache: false)
        }
        let loader = self.loader
        networkLoadCount += 1
        let task = Task<ChapterContentReport, Never> {
            await loader.loadContent(
                book: book,
                chapter: chapter,
                source: source,
                nextChapterURL: nextChapterURL,
                maxPages: maxPages
            )
        }
        inFlight[key] = (task, isPrefetch)
        // The caller that started the request owns it: cancelling that caller
        // still cancels the network load, as before requests were shared.
        let report = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if inFlight[key]?.task == task { inFlight[key] = nil }
        await saveContent(report, book: book, chapter: chapter, source: source)
        return .init(report: report, loadedFromCache: false)
    }

    public func saveContent(_ report: ChapterContentReport, book: Book, chapter: BookChapter, source: BookSource) async {
        if !Task.isCancelled, !report.diagnostics.contains(where: { $0.severity == .error }),
           !report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? await cache.save(.init(
                bookURL: book.bookUrl,
                chapterURL: chapter.url,
                title: report.title,
                content: report.content,
                supplementalContent: report.supplementalContent,
                sourceID: source.id,
                loginStamp: CachedChapterContent.loginStamp(for: source)
            ))
        }
    }

    public func saveEditedContent(book: Book, chapter: BookChapter, title: String?, content: String) async throws {
        let value = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw ChapterContentCacheError.invalidEntry }
        try await cache.save(.init(
            bookURL: book.bookUrl,
            chapterURL: chapter.url,
            title: title,
            content: content,
            sourceID: book.origin,
            isUserEdited: true
        ))
    }

    @discardableResult
    public func prefetch(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String? = nil
    ) async -> Bool {
        await cacheChapter(book: book, chapter: chapter, source: source, nextChapterURL: nextChapterURL) == .cached
    }

    /// 缓存一章，并说明结果：本来就有可用缓存、这次取到并存好、还是没取到（缓存面板据此统计失败章节）。
    public func cacheChapter(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String? = nil
    ) async -> ChapterCacheOutcome {
        // 与 load() 同一判定：配置指纹已过期的缓存不能算“已缓存”，否则离线缓存会跳过它，
        // 阅读时却因指纹不符而重新走网络。
        if let cached = try? await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url),
           Self.isUsable(cached, for: source) { return .alreadyCached }
        let result = await load(book: book, chapter: chapter, source: source, nextChapterURL: nextChapterURL,
                                maxPages: 20, forceRefresh: false, isPrefetch: true)
        guard !Task.isCancelled else { return .cancelled }
        let ok = !result.report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !result.report.diagnostics.contains(where: { $0.severity == .error })
        return ok ? .cached : .failed
    }

    static func isUsable(_ cached: CachedChapterContent, for source: BookSource) -> Bool {
        guard let sourceID = cached.sourceID else { return true }
        return sourceID == source.id
            && (cached.isUserEdited == true || cached.loginStamp == CachedChapterContent.loginStamp(for: source))
    }

    public func invalidate(bookURL: String) async {
        try? await cache.remove(bookURL: bookURL)
    }
}

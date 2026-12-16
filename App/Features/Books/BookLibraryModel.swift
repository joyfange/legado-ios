import Foundation
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

final class LocalBookImportFile: @unchecked Sendable {
    let url: URL
    private let hasSecurityScope: Bool

    init(url: URL) {
        self.url = url
        hasSecurityScope = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }
}

enum AppBookChapterRepository {
    static func live() -> any BookChapterRepository {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        guard let database = try? LegadoDatabase(url: base.appendingPathComponent("legado.sqlite3")) else {
            return FileBookChapterRepository.live()
        }
        return SQLiteBookChapterRepository(
            database: database,
            legacyDirectory: base.appendingPathComponent("Chapters", isDirectory: true)
        )
    }
}

struct ShelfUpdateSummary: Sendable {
    var checked = 0
    var failed = 0
    var added = 0
    var names: [String] = []
}

/// 书架更新的高级设置（其他设置 →「书架更新」）。
struct ShelfUpdateSettings {
    static let foregroundIntervalKey = "shelfUpdate.foregroundMinutes"
    static let concurrencyKey = "shelfUpdate.concurrency"
    static let skipIdleDaysKey = "shelfUpdate.skipIdleDays"
    static let backgroundKey = "shelfUpdate.background"
    static let notifyKey = "shelfUpdate.notify"

    /// 回到前台时，距上次检查超过多少分钟再查一次；0 关闭。
    var foregroundIntervalMinutes: Int
    /// 同时检查几本。
    var concurrency: Int
    /// 跳过超过多少天没读的书；0 不跳过。
    var skipIdleDays: Int

    static var current: ShelfUpdateSettings {
        let defaults = UserDefaults.standard
        return ShelfUpdateSettings(
            foregroundIntervalMinutes: defaults.object(forKey: foregroundIntervalKey) as? Int ?? 30,
            concurrency: min(max(defaults.object(forKey: concurrencyKey) as? Int ?? 4, 1), 8),
            skipIdleDays: defaults.object(forKey: skipIdleDaysKey) as? Int ?? 0
        )
    }
}

@MainActor
final class BookLibraryModel: ObservableObject {
    @Published private(set) var books: [Book] = []
    /// 首次从数据库读完书架后为 true。读完之前书架不显示「空书架」占位，避免启动时闪一下。
    @Published private(set) var hasLoaded = false
    @Published private(set) var groups: [BookGroup] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var updateMessage: String?
    @Published private(set) var isCheckingUpdates = false
    /// 书架更新进度（参考应用顶部的「刷新中 3/12」）。
    @Published private(set) var shelfUpdateProgress: (done: Int, total: Int) = (0, 0)
    /// 上次完整检查书架更新的时间（回到前台时据此判断要不要再查一次）。
    private var lastShelfCheck: Date? {
        get { progressDefaults.object(forKey: "bookshelf.lastUpdateCheck") as? Date }
        set { progressDefaults.set(newValue, forKey: "bookshelf.lastUpdateCheck") }
    }
    /// 章节已全部缓存（下载完）的书，供「已下载」书架使用。
    @Published private(set) var downloadedURLs: Set<String> = []

    private let repository: any BookRepository
    private let localDirectory: URL
    let localFiles: LocalFileService
    private let localService = LocalBookService.live()
    private let updateCoordinator: BookUpdateCoordinator
    private let chapterRepository: any BookChapterRepository
    private let groupRepository: any BookGroupRepository
    /// EPUB 标注所在的数据库：书移出书架 / 删掉文件时一起删它的标注（测试和演示可不传）。
    private let annotationDatabase: LegadoDatabase?
    private let pendingProgressKey = "pendingBookReadingProgress"
    private let progressDefaults: UserDefaults
    private var pendingProgress: [String: BookProgress]
    private var bookSaveTask: Task<Bool, Never>?
    private var bookSaveGeneration = 0
    private var persistedBooks: [Book] = []
    private var groupSaveTask: Task<Bool, Never>?
    private var groupSaveGeneration = 0
    private var persistedGroups: [BookGroup] = []
    private var deletingGroupIDs: Set<Int64> = []
    /// 只有正式书架（live）补默认智能书架；测试和演示用的模型保持原来的分组。
    private var seedsSmartShelves = false

    init(
        repository: any BookRepository,
        localDirectory: URL? = nil,
        updateCoordinator: BookUpdateCoordinator = .init(),
        chapterRepository: any BookChapterRepository = FileBookChapterRepository.live(),
        groupRepository: any BookGroupRepository = InMemoryBookGroupRepository(),
        progressDefaults: UserDefaults = .standard,
        annotationDatabase: LegadoDatabase? = nil
    ) {
        self.repository = repository
        self.annotationDatabase = annotationDatabase
        self.localDirectory = localDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("LegadoLocalBooks")
        localFiles = LocalFileService(directory: self.localDirectory)
        self.updateCoordinator = updateCoordinator
        self.chapterRepository = chapterRepository
        self.groupRepository = groupRepository
        self.progressDefaults = progressDefaults
        pendingProgress = (progressDefaults.data(forKey: pendingProgressKey)
            .flatMap { try? JSONDecoder().decode([String: BookProgress].self, from: $0) }) ?? [:]
    }

    static func live() -> BookLibraryModel {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        let legacyBooks = base.appendingPathComponent("books.json")
        guard let database = try? LegadoDatabase(url: base.appendingPathComponent("legado.sqlite3")) else {
            let model = BookLibraryModel(
                repository: FileBookRepository(fileURL: legacyBooks),
                localDirectory: base.appendingPathComponent("LocalBooks", isDirectory: true),
                groupRepository: FileBookGroupRepository(fileURL: base.appendingPathComponent("book-groups.json"))
            )
            model.seedsSmartShelves = true
            return model
        }
        let chapters = SQLiteBookChapterRepository(
            database: database,
            legacyDirectory: base.appendingPathComponent("Chapters", isDirectory: true)
        )
        let model = BookLibraryModel(
            repository: SQLiteBookRepository(database: database, legacyFileURL: legacyBooks),
            localDirectory: base.appendingPathComponent("LocalBooks", isDirectory: true),
            updateCoordinator: BookUpdateCoordinator(repository: chapters),
            chapterRepository: chapters,
            groupRepository: SQLiteBookGroupRepository(
                database: database,
                legacyFileURL: base.appendingPathComponent("book-groups.json")
            ),
            annotationDatabase: database
        )
        model.seedsSmartShelves = true
        return model
    }

    static func demo(books: [Book]) -> BookLibraryModel {
        BookLibraryModel(repository: InMemoryBookRepository(books: books))
    }

    /// 正在进行的读取：几处同时要求读取（启动、外部导入、回到前台）时合成一次，
    /// 避免后完成的那次用旧数据覆盖刚导入的书。
    private var loadTask: Task<Void, Never>?

    func load() async {
        if let loadTask { await loadTask.value; return }
        let task = Task { await performLoad() }
        loadTask = task
        await task.value
        loadTask = nil
    }

    /// 确保书架已经完整读好（正在读就等它读完），再往里加书。
    func ensureLoaded() async {
        if let loadTask { await loadTask.value } else if !hasLoaded { await load() }
    }

    private func performLoad() async {
        do {
            async let storedBooks = repository.load()
            async let storedGroups = groupRepository.load()
            books = try await storedBooks
            persistedBooks = books
            hasLoaded = true
            groups = try await storedGroups
            persistedGroups = groups
            if groups.isEmpty {
                await persistGroups([.init(groupId: BookGroup.idAll, groupName: "全部", order: 0)])
            }
            await seedSmartShelves()
            await relocateLocalBooks()
            await refreshDownloaded()
            for book in books where book.origin == "local" && book.coverUrl?.isEmpty != false {
                guard !Task.isCancelled, let url = URL(string: book.bookUrl),
                      url.isFileURL, url.pathExtension.lowercased() == "epub" else { continue }
                if let cover = try? await Task.detached(priority: .utility, operation: { [localService] in
                    try localService.loadCover(at: url)
                }).value {
                    await restoreLocalCover(for: book, dataURL: "data:image/png;base64,\(cover.base64EncodedString())")
                }
            }
        } catch {
            hasLoaded = true
            errorMessage = error.localizedDescription
        }
    }

    func contains(_ book: Book) -> Bool {
        books.contains { $0.bookUrl == book.bookUrl }
    }

    func addOrUpdate(_ book: Book) async {
        var book = book
        if let existing = books.first(where: { $0.bookUrl == book.bookUrl }),
           existing.durChapterTime > book.durChapterTime {
            applyProgress(BookProgress(book: existing), to: &book)
        }
        let pending = pendingProgress[book.bookUrl]
        if let pending {
            if pending.durChapterTime > book.durChapterTime {
                applyProgress(pending, to: &book)
            }
        }
        var updated = books
        if let index = updated.firstIndex(where: { $0.bookUrl == book.bookUrl }) {
            updated[index] = book
        } else {
            updated.append(book)
        }
        if await persist(updated), let pending, pendingProgress[book.bookUrl] == pending {
            pendingProgress[book.bookUrl] = nil
            persistPendingProgress()
        }
    }

    func replace(oldBookURL: String, with book: Book) async {
        guard books.contains(where: { $0.bookUrl == oldBookURL }) else {
            await addOrUpdate(book)
            return
        }
        var updated = books.filter { $0.bookUrl == oldBookURL || $0.bookUrl != book.bookUrl }
        guard let index = updated.firstIndex(where: { $0.bookUrl == oldBookURL }) else { return }
        updated[index] = book
        if await persist(updated), oldBookURL != book.bookUrl {
            await cleanupRemovedBooks([oldBookURL])
        }
    }

    func updateProgress(for book: Book, chapter: BookChapter, position: Int = 0, epubLocation: String? = nil) async {
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl }) else {
            var reading = book
            if epubLocation != nil, reading.readConfig == nil { reading.readConfig = BookReadConfig() }
            reading.readConfig?.epubLocation = epubLocation
            reading.durChapterIndex = chapter.index
            reading.durChapterTitle = chapter.title
            reading.durChapterPos = max(position, 0)
            reading.durChapterTime = Int64(Date().timeIntervalSince1970 * 1_000)
            pendingProgress[book.bookUrl] = BookProgress(book: reading)
            persistPendingProgress()
            return
        }
        var updated = books
        if epubLocation != nil, updated[index].readConfig == nil { updated[index].readConfig = BookReadConfig() }
        updated[index].readConfig?.epubLocation = epubLocation
        updated[index].durChapterIndex = chapter.index
        updated[index].durChapterTitle = chapter.title
        updated[index].durChapterPos = max(position, 0)
        updated[index].durChapterTime = Int64(Date().timeIntervalSince1970 * 1_000)
        updated[index].lastCheckCount = 0
        updated[index].totalChapterNum = max(updated[index].totalChapterNum, chapter.index + 1)
        await persist(updated)
    }

    private func applyProgress(_ progress: BookProgress, to book: inout Book) {
        if progress.epubLocation != nil, book.readConfig == nil { book.readConfig = BookReadConfig() }
        book.readConfig?.epubLocation = progress.epubLocation
        book.durChapterIndex = progress.durChapterIndex
        book.durChapterTitle = progress.durChapterTitle
        book.durChapterPos = progress.durChapterPos
        book.durChapterTime = progress.durChapterTime
    }

    func restoreLocalCover(for book: Book, dataURL: String) async {
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl }),
              books[index].origin == "local", books[index].coverUrl?.isEmpty != false else { return }
        var updated = books
        updated[index].coverUrl = dataURL
        await persist(updated)
    }

    private func persistPendingProgress() {
        if pendingProgress.isEmpty {
            progressDefaults.removeObject(forKey: pendingProgressKey)
        } else if let data = try? JSONEncoder().encode(pendingProgress) {
            progressDefaults.set(data, forKey: pendingProgressKey)
        }
    }

    /// 检查书架更新。
    /// · 并发 4 本一起查（原来一本一本排队，书多时要等很久，看起来像「没反应」）；
    /// · 每查完一本立即合并进书架，红点马上出现，不用等全部查完；
    /// · `quiet`：下拉 / 启动 / 回到前台时只在有新章节或有失败时提示一句，不弹窗打断。
    @discardableResult
    func checkForUpdates(sources: [BookSource], onlyRead: Bool = false, quiet: Bool = false) async -> ShelfUpdateSummary {
        guard !isCheckingUpdates else { return ShelfUpdateSummary() }
        let sourceByURL = Dictionary(sources.map { ($0.bookSourceUrl, $0) }, uniquingKeysWith: { _, latest in latest })
        let settings = ShelfUpdateSettings.current
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let requestedBooks = books.filter { book in
            guard book.canUpdate, book.origin != "local", !onlyRead || book.durChapterTime > 0 else { return false }
            // 「跳过长期未读」：读过、但超过 N 天没打开的书不再检查（没读过的书照常检查）。
            if settings.skipIdleDays > 0, book.durChapterTime > 0,
               now - book.durChapterTime > Int64(settings.skipIdleDays) * 86_400_000 { return false }
            return true
        }
        isCheckingUpdates = true
        updateMessage = nil
        shelfUpdateProgress = (0, requestedBooks.count)
        defer { isCheckingUpdates = false }

        var checked = 0
        var added = 0
        var failed = 0
        var updatedNames: [String] = []
        let jobs = requestedBooks.compactMap { book -> (Book, BookSource)? in
            guard let source = sourceByURL[book.origin], source.enabled else {
                failed += 1
                return nil
            }
            return (book, source)
        }
        shelfUpdateProgress = (failed, requestedBooks.count)
        let coordinator = updateCoordinator
        await withTaskGroup(of: (Book, BookUpdateReport).self) { group in
            var iterator = jobs.makeIterator()
            for _ in 0..<min(settings.concurrency, jobs.count) {
                if let job = iterator.next() {
                    group.addTask { (job.0, await coordinator.refresh(book: job.0, source: job.1)) }
                }
            }
            while let result = await group.next() {
                let (requestedBook, report) = result
                if let job = iterator.next() {
                    group.addTask { (job.0, await coordinator.refresh(book: job.0, source: job.1)) }
                }
                checked += 1
                shelfUpdateProgress = (shelfUpdateProgress.done + 1, shelfUpdateProgress.total)
                guard report.refreshed else { failed += 1; continue }
                // 网络请求期间书架可能变了（阅读进度、删书），合并到当前书架，不会把删掉的书加回来。
                guard let index = books.firstIndex(where: {
                    $0.bookUrl == requestedBook.bookUrl && $0.origin == requestedBook.origin
                }) else { continue }
                var updated = books
                let merged = BookUpdateMerger().merge(
                    book: updated[index],
                    oldChapters: [],
                    newChapters: report.chapters,
                    now: report.book.lastCheckTime
                )
                updated[index] = merged.book
                if merged.addedChapterCount > 0 {
                    // 没读之前多次检查累加，不会被下一次的数字盖掉。
                    updated[index].lastCheckCount = books[index].lastCheckCount + merged.addedChapterCount
                    added += merged.addedChapterCount
                    updatedNames.append(updated[index].name)
                }
                await persist(updated)
            }
        }
        lastShelfCheck = Date()
        let summary = ShelfUpdateSummary(checked: checked, failed: failed, added: added, names: updatedNames)

        if quiet {
            if added > 0 {
                let names = updatedNames.prefix(2).map { "《\($0)》" }.joined(separator: "、")
                updateMessage = updatedNames.count > 2
                    ? "\(names)等 \(updatedNames.count) 本书有 \(added) 章更新"
                    : "\(names)有 \(added) 章更新"
            } else if checked > 0 {
                updateMessage = failed > 0
                    ? "已检查 \(checked) 本，暂无新章节（\(failed) 本书源不可用）"
                    : "已检查 \(checked) 本，暂无新章节"
            }
            return summary
        }
        if checked == 0 && failed == 0 {
            updateMessage = "书架里暂时没有可更新的网络书籍。"
        } else if failed > 0 {
            updateMessage = "已检查 \(checked) 本，发现 \(added) 个新章节；另有 \(failed) 本因书源不可用或解析失败未更新。"
        } else {
            updateMessage = added > 0 ? "更新完成，共发现 \(added) 个新章节。" : "更新完成，已是最新目录。"
        }
        return summary
    }

    /// 回到前台 / 打开书架时：距上次检查超过 `interval` 才再查一次。
    /// 回到前台：按「自动检查间隔」判断要不要再查（间隔为 0 = 关闭）。
    func checkForUpdatesIfStale(sources: [BookSource]) async {
        let minutes = ShelfUpdateSettings.current.foregroundIntervalMinutes
        guard minutes > 0 else { return }
        if let last = lastShelfCheck, Date().timeIntervalSince(last) < TimeInterval(minutes * 60) { return }
        await checkForUpdates(sources: sources, onlyRead: UserDefaults.standard.bool(forKey: "onlyUpdateRead"), quiet: true)
    }

    func remove(at offsets: IndexSet) async {
        var updated = books
        updated.remove(atOffsets: offsets)
        let removed = Set(books.map(\.bookUrl)).subtracting(updated.map(\.bookUrl))
        if await persist(updated) { await cleanupRemovedBooks(removed) }
    }

    /// 默认书架：正在读 / 想读 / 已读完 / 全部 / 已下载 / 本地。只在第一次补齐一次，
    /// 之后用户隐藏、改名、排序都保留（智能书架不能删除，只能隐藏）。
    private func seedSmartShelves() async {
        let key = "bookshelf.smartShelvesSeeded.v1"
        guard seedsSmartShelves, !progressDefaults.bool(forKey: key) else { return }
        let defaults: [(Int64, String)] = [
            (BookGroup.idReading, "正在读"), (BookGroup.idWantToRead, "想读"), (BookGroup.idFinished, "已读完"),
            (BookGroup.idAll, "全部"), (BookGroup.idDownloaded, "已下载"), (BookGroup.idLocal, "本地")
        ]
        var updated = groups
        for (order, item) in defaults.enumerated() {
            if let index = updated.firstIndex(where: { $0.groupId == item.0 }) {
                updated[index].order = order
                updated[index].show = true
            } else {
                updated.append(.init(groupId: item.0, groupName: item.1, order: order))
            }
        }
        // 自定义书架排在默认书架后面，保持原来的先后。
        let custom = updated.filter { !defaults.map(\.0).contains($0.groupId) }.sorted { $0.order < $1.order }
        for (offset, group) in custom.enumerated() {
            if let index = updated.firstIndex(where: { $0.groupId == group.groupId }) {
                updated[index].order = defaults.count + offset
            }
        }
        if await persistGroups(updated) { progressDefaults.set(true, forKey: key) }
    }

    /// 读完：有目录、读到了最后一章。
    static func isFinished(_ book: Book) -> Bool {
        let started = book.durChapterIndex > 0 || book.durChapterPos > 0 || book.durChapterTime > 0
        return started && book.totalChapterNum > 0 && book.durChapterIndex >= book.totalChapterNum - 1
    }

    static func isReading(_ book: Book) -> Bool {
        let started = book.durChapterIndex > 0 || book.durChapterPos > 0 || book.durChapterTime > 0
        return started && !isFinished(book)
    }

    static func isWantToRead(_ book: Book) -> Bool {
        !(book.durChapterIndex > 0 || book.durChapterPos > 0 || book.durChapterTime > 0)
    }

    /// 重新统计已下载的书（网络书的章节缓存数达到目录章数）。
    func refreshDownloaded() async {
        let candidates = books.filter { $0.origin != "local" && $0.totalChapterNum > 0 }
        let urls = candidates.map(\.bookUrl)
        let counts = (try? await ChapterContentCache.live().cachedChapterCounts(bookURLs: urls)) ?? [:]
        let done = Set(candidates.filter { counts[$0.bookUrl, default: 0] >= $0.totalChapterNum }.map(\.bookUrl))
        if done != downloadedURLs { downloadedURLs = done }
    }

    /// 把书标记为「正在读」：没开始读的书记一个阅读时间，就会从「想读」移到「正在读」。
    func markReading(_ book: Book) async {
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl }) else { return }
        var updated = books
        if Self.isWantToRead(updated[index]) {
            updated[index].durChapterTime = Int64(Date().timeIntervalSince1970 * 1_000)
        }
        await persist(updated)
    }

    /// 「移至书架」里切换正在读 / 想读：想读的书清掉开始阅读的标记（回到第一章），正在读的书记上阅读时间。
    func setReadingStatus(_ book: Book, reading: Bool) async {
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl }) else { return }
        let isWant = Self.isWantToRead(books[index])
        if reading {
            if isWant { await markReading(book) }
        } else if !isWant {
            var updated = books
            updated[index].durChapterIndex = 0
            updated[index].durChapterPos = 0
            updated[index].durChapterTime = 0
            await persist(updated)
        }
    }

    func count(in group: BookGroup) -> Int { books(in: group).count }

    var visibleGroups: [BookGroup] {
        groups.filter(\.show).sorted {
            $0.order == $1.order ? $0.groupId < $1.groupId : $0.order < $1.order
        }
    }

    func books(in group: BookGroup) -> [Book] {
        switch group.groupId {
        case BookGroup.idAll: return books
        case BookGroup.idLocal: return books.filter { $0.origin == "local" }
        case BookGroup.idNetNone: return books.filter { $0.origin != "local" && $0.group == 0 }
        case BookGroup.idLocalNone: return books.filter { $0.origin == "local" && $0.group == 0 }
        case BookGroup.idReading: return books.filter(Self.isReading)
        case BookGroup.idWantToRead: return books.filter(Self.isWantToRead)
        case BookGroup.idFinished: return books.filter(Self.isFinished)
        case BookGroup.idDownloaded: return books.filter { downloadedURLs.contains($0.bookUrl) }
        default:
            return group.groupId > 0
                ? books.filter { ($0.group & group.groupId) != 0 }
                : books
        }
    }

    func createGroup(name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !groups.contains(where: { $0.groupName == name }) else { return }
        let used = groups.filter { $0.groupId > 0 }.reduce(Int64(0)) { $0 | $1.groupId }
            | books.reduce(Int64(0)) { $0 | $1.group }
            | deletingGroupIDs.reduce(Int64(0), |)
        guard let nextID = (0..<63).map({ Int64(1) << $0 }).first(where: { used & $0 == 0 }) else {
            errorMessage = "自定义分组已达到上限（63 个），请先删除不再使用的分组。"
            return
        }
        await persistGroups(groups + [.init(groupId: nextID, groupName: name, order: groups.count)])
    }

    func renameGroup(_ group: BookGroup, name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        var updated = groups
        updated[index].groupName = name
        await persistGroups(updated)
    }

    func setGroupVisible(_ group: BookGroup, visible: Bool) async {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        var updated = groups
        updated[index].show = visible
        await persistGroups(updated)
    }

    func moveGroups(from offsets: IndexSet, to destination: Int) async {
        var editable = groups.filter { $0.groupId > 0 }.sorted { $0.order < $1.order }
        editable.move(fromOffsets: offsets, toOffset: destination)
        var updated = groups
        for (order, group) in editable.enumerated() {
            if let index = updated.firstIndex(where: { $0.id == group.id }) {
                updated[index].order = order + 1
            }
        }
        await persistGroups(updated)
    }

    /// 按给定顺序重排全部书架（含系统书架）。
    func reorderGroups(_ ids: [Int64]) async {
        var updated = groups
        for (order, id) in ids.enumerated() {
            if let index = updated.firstIndex(where: { $0.groupId == id }) { updated[index].order = order }
        }
        guard updated != groups else { return }
        _ = await persistGroups(updated)
    }

    func deleteGroup(_ group: BookGroup) async {
        guard group.groupId > 0, !deletingGroupIDs.contains(group.id),
              let stored = groups.first(where: { $0.id == group.id }) else { return }
        deletingGroupIDs.insert(group.id)
        defer { deletingGroupIDs.remove(group.id) }
        guard await persistGroups(groups.filter { $0.id != group.id }) else { return }
        var updated = books
        for index in updated.indices { updated[index].group &= ~group.groupId }
        if !(await persist(updated)) {
            let saveError = errorMessage
            await persistGroups(groups + [stored])
            errorMessage = saveError
        }
    }

    func setBook(_ book: Book, in group: BookGroup, included: Bool) async {
        guard group.groupId > 0, let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        var updated = books
        if included { updated[index].group |= group.groupId }
        else { updated[index].group &= ~group.groupId }
        await persist(updated)
    }

    func setBook(_ book: Book, groupIDs: Set<Int64>) async {
        guard let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        let customMask = groups.reduce(Int64(0)) { value, group in
            group.groupId > 0 ? value | group.groupId : value
        }
        let selectedMask = groupIDs.reduce(Int64(0), |)
        var updated = books
        updated[index].group = (updated[index].group & ~customMask) | selectedMask
        await persist(updated)
    }

    func remove(bookURL: String) async {
        if await persist(books.filter { $0.bookUrl != bookURL }) {
            await cleanupRemovedBooks([bookURL])
        }
    }

    private func cleanupRemovedBooks(_ urls: Set<String>) async {
        for url in urls where !books.contains(where: { $0.bookUrl == url }) {
            pendingProgress[url] = nil
            try? await chapterRepository.remove(bookURL: url)
            Self.removeLocalArtifacts(forBookURL: url)
            await removeAnnotations(bookURL: url)
        }
        persistPendingProgress()
    }

    /// 书已经不在书架上：删掉它的 EPUB 标注（高亮、底线、笔记）。
    private func removeAnnotations(bookURL: String) async {
        guard let annotationDatabase, !books.contains(where: { $0.bookUrl == bookURL }) else { return }
        try? await annotationDatabase.deleteAnnotations(bookURL: bookURL)
    }

    func importLocalFiles(_ urls: [URL]) async {
        await importPickedLocalFiles(urls.map { LocalBookImportFile(url: $0) })
    }

    func importPickedLocalFiles(_ files: [LocalBookImportFile]) async {
        // Keep the picker grants alive through the review and asynchronous copy.
        defer { withExtendedLifetime(files) {} }
        var failures: [String] = []
        for file in files {
            let url = file.url
            do {
                let stored = try await localFiles.importFile(from: url)
                do {
                    switch try await addLocalFile(at: stored, originalName: url.deletingPathExtension().lastPathComponent) {
                    case .added:
                        break
                    case .alreadyOnShelf(let existing):
                        // 同一本书重复导入：书架上那条不动，删掉刚复制进来的副本。
                        if existing != stored.absoluteString, let staged = try? await localFiles.stageRemoval(stored) {
                            try? await localFiles.finishRemoval(staged)
                        }
                    case .replaced(let previous):
                        // 新版本替换了旧文件：旧文件已经没有书架记录指向它，一起删掉（丢失的旧路径本来就不存在）。
                        if let old = URL(string: previous), old.isFileURL, FileManager.default.fileExists(atPath: old.path),
                           !books.contains(where: { $0.bookUrl == previous }),
                           let staged = try? await localFiles.stageRemoval(old) {
                            try? await localFiles.finishRemoval(staged)
                        }
                        // 书架那条记录换成了新文件：按文件名存的阅读设置跟过来，旧文件的播放缓存清掉。
                        if let old = URL(string: previous), old.isFileURL, old.lastPathComponent != stored.lastPathComponent {
                            LocalBookArtifacts.move(from: previous, to: stored.absoluteString)
                        }
                    }
                } catch {
                    if let staged = try? await localFiles.stageRemoval(stored) {
                        try? await localFiles.finishRemoval(staged)
                    }
                    throw error
                }
            } catch {
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        errorMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    /// 本地书记录的是文件的绝对路径。iOS 每次安装或更新应用，应用沙盒的路径（中间那段 UUID）都可能变，
    /// 书架上的书就会显示「本地书文件已丢失」，文件其实还在 LocalBooks 目录里。
    /// 打开书架时按文件名在当前目录里重新找到它，改写路径，阅读进度和书签都保留。
    @discardableResult
    func relocateLocalBooks() async -> [String: String] {
        let directory = localDirectory.standardizedFileURL
        let fm = FileManager.default
        var updated = books
        var moved: [(old: String, new: String)] = []
        let missing = updated.indices.filter { index in
            guard updated[index].origin == "local", let url = URL(string: updated[index].bookUrl), url.isFileURL else { return false }
            return !fm.fileExists(atPath: url.path)
        }
        guard !missing.isEmpty else { return [:] }
        var dropped: [Int] = []
        // LocalBooks 里还没被书架引用的文件（按文件名、再按解析出的书名作者去配对）。
        func unclaimed() -> [URL] {
            let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            let claimed = Set(updated.compactMap { URL(string: $0.bookUrl)?.standardizedFileURL.path })
            return files.filter { LocalBookService.supports($0) && !claimed.contains($0.standardizedFileURL.path) }
        }
        for index in missing {
            guard let url = URL(string: updated[index].bookUrl) else { continue }
            let pool = unclaimed()
            let name = url.lastPathComponent
            var match = pool.first { $0.lastPathComponent == name }
                ?? pool.first { $0.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
                    == name.precomposedStringWithCanonicalMapping.lowercased() }
            if match == nil {
                // 文件名对不上（以前导入时改过名、加过「(2)」等）：解析文件的书名和作者来认。
                let book = updated[index]
                let sameKind = pool.filter { $0.pathExtension.lowercased() == url.pathExtension.lowercased() }
                for file in sameKind {
                    let report = try? await Task.detached(priority: .utility) { [localService] in try localService.openFile(at: file) }.value
                    guard let parsed = report?.book else { continue }
                    if parsed.name == book.name, parsed.author == book.author || book.author.isEmpty || parsed.author.isEmpty {
                        match = file
                        break
                    }
                }
                // 只剩一本同类型的文件、书架上也只丢了一本：基本可以确定是它。
                if match == nil, missing.count == 1, sameKind.count == 1,
                   sameKind[0].deletingPathExtension().lastPathComponent.contains(book.name) {
                    match = sameKind[0]
                }
            }
            if match == nil {
                // 文件还在，但书架上已经有另一条记录指向它（之前「丢失」后又重新导入了一次）：
                // 合并成一本，进度取较新的那条，不再留一条打不开的。
                let candidate = directory.appendingPathComponent(name).standardizedFileURL.path
                if let other = updated.indices.first(where: { other in
                    other != index && URL(string: updated[other].bookUrl)?.standardizedFileURL.path == candidate
                }) {
                    if updated[index].durChapterTime > updated[other].durChapterTime {
                        applyProgress(BookProgress(book: updated[index]), to: &updated[other])
                    }
                    moved.append((updated[index].bookUrl, updated[other].bookUrl))
                    dropped.append(index)
                    continue
                }
            }
            guard let match else { continue }
            moved.append((updated[index].bookUrl, match.absoluteString))
            updated[index].bookUrl = match.absoluteString
            updated[index].originName = match.lastPathComponent
        }
        for index in dropped.sorted(by: >) { updated.remove(at: index) }
        guard !moved.isEmpty, await persist(updated) else { return [:] }
        for (old, new) in moved {
            if let progress = pendingProgress.removeValue(forKey: old) { pendingProgress[new] = progress }
            try? await chapterRepository.remove(bookURL: old)
        }
        persistPendingProgress()
        return Dictionary(moved.map { ($0.old, $0.new) }, uniquingKeysWith: { first, _ in first })
    }

    /// 把一个本地书文件加到书架上的结果。
    enum LocalFileAddOutcome: Equatable {
        /// 新加了一本书。
        case added
        /// 书架上已有这本书（同一路径，或同名同作者且文件内容完全一样）：什么都没改。
        case alreadyOnShelf(existing: String)
        /// 书架上同名同作者的本地书换成了这个文件（原文件丢了，或重新导入了新版本）：进度、分组、书签都保留。
        case replaced(previous: String)
    }

    @discardableResult
    /// - Parameter originalName: 导入时用户选的文件名（不含扩展名）。导入的副本重名时会被改成「书名 (2).txt」，
    ///   TXT 的书名取自文件名，用原来的名字才认得出是同一本书。
    func addLocalFile(at url: URL, originalName: String? = nil) async throws -> LocalFileAddOutcome {
        guard !books.contains(where: { $0.bookUrl == url.absoluteString }) else { return .alreadyOnShelf(existing: url.absoluteString) }
        var report = try await Task.detached { [localService] in try localService.openFile(at: url) }.value
        let storedStem = url.deletingPathExtension().lastPathComponent
        if let originalName, !originalName.isEmpty, url.pathExtension.lowercased() == "txt",
           report.book.name == storedStem {
            report.book.name = originalName
        } else if let originalName, !originalName.isEmpty, originalName != storedStem {
            // PDF、漫画、有声书的书名也取自文件名：书库里重名的副本叫「书名 (2).pdf」，书名就成了「书名 (2)」，
            // 重新导入同一本书的新版本时认不出来，书架上多出一本。和 TXT 一样用导入时的原文件名（同样把下划线换成空格）。
            let clean: (String) -> String = {
                $0.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n-,"))
            }
            if report.book.name == storedStem {
                report.book.name = originalName
            } else if report.book.name == clean(storedStem), !clean(originalName).isEmpty {
                report.book.name = clean(originalName)
            }
        }
        guard !books.contains(where: { $0.bookUrl == url.absoluteString }) else { return .alreadyOnShelf(existing: url.absoluteString) }
        // 书架上同名同作者的本地书：不同格式（PDF 和有声书、EPUB 和 TXT……）或不同文件可以并存；
        // 同一个文件（内容完全一样，或同格式、同原文件名的新版本）重新导入时接回原来那条记录，进度、分组、书签都保留。
        // 原文件丢了（应用更新后沙盒路径变了）的同格式记录也接到新文件上。
        // 旧版本按 EPUB 导入的漫画重新导入原来的 CBZ / ZIP 时同样接回（进度保留）。
        // 同名同作者的书源书不受影响：本地版和网络版可以同时在书架上。
        let newFormat = LocalBookIdentity.format(ofFileURL: url)
        let newStem = originalName.flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent
        let candidates = books.compactMap { book -> String? in
            guard book.origin == "local", book.name == report.book.name, book.author == report.book.author,
                  URL(string: book.bookUrl)?.isFileURL == true else { return nil }
            return book.bookUrl
        }
        var matchedURL: String?
        var matchedRank = Int.max
        for candidate in candidates {
            guard let old = URL(string: candidate) else { continue }
            let exists = FileManager.default.fileExists(atPath: old.path)
            var oldFormat = LocalBookIdentity.format(ofFileURL: old)
            if oldFormat == "epub", newFormat == "comic" {
                // 旧版本转成 EPUB 的漫画：文件还在时看里面是不是漫画；文件丢了没法看，当它是。
                var legacy = true
                if exists {
                    legacy = await Task.detached(priority: .utility) { LocalMangaArchive.isLegacyComicEPUB(old) }.value
                }
                if legacy { oldFormat = "comic" }
            }
            guard oldFormat == newFormat else { continue }
            let sameName = LocalBookIdentity.sameOriginalFile(old.deletingPathExtension().lastPathComponent, newStem)
            if exists {
                let identical = await Task.detached(priority: .utility) {
                    FileManager.default.contentsEqual(atPath: old.path, andPath: url.path)
                }.value
                // 同一个文件又导入了一次：书架不变，交给调用方删掉多出来的副本。
                if identical { return .alreadyOnShelf(existing: candidate) }
            }
            // 同名的新版本优先，其次文件已丢失的同名记录，再次文件已丢失的同格式记录；文件还在的不同名文件并存。
            let rank: Int
            if sameName {
                rank = exists ? 0 : 1
            } else {
                rank = exists ? Int.max : 2
            }
            if rank < matchedRank {
                matchedURL = candidate
                matchedRank = rank
            }
        }
        if let matchedURL, let index = books.firstIndex(where: { $0.bookUrl == matchedURL }) {
            let existing = books[index].bookUrl
            // 原文件丢了（应用更新后沙盒路径变了），或重新导入了这本书的新版本：
            // 改成指向新文件，阅读进度、分组、书签都不丢，也不会多出一本同名书。
            var updated = books
            updated[index].bookUrl = report.book.bookUrl
            updated[index].originName = report.book.originName
            if updated[index].coverUrl?.isEmpty != false { updated[index].coverUrl = report.book.coverUrl }
            updated[index].totalChapterNum = report.book.totalChapterNum
            updated[index].latestChapterTitle = report.book.latestChapterTitle
            if report.book.totalChapterNum > 0, updated[index].durChapterIndex >= report.book.totalChapterNum {
                updated[index].durChapterIndex = report.book.totalChapterNum - 1
                updated[index].durChapterPos = 0
            }
            guard await persist(updated) else { throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库") }
            if let progress = pendingProgress.removeValue(forKey: existing) {
                pendingProgress[report.book.bookUrl] = progress
                persistPendingProgress()
            }
            try? await chapterRepository.remove(bookURL: existing)
            return .replaced(previous: existing)
        }
        guard await persist(books + [report.book]) else {
            throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库")
        }
        return .added
    }

    func renameLocalFile(at url: URL, to name: String) async throws {
        let target = try await localFiles.rename(url, to: name)
        guard target != url else { return }
        var updated = books
        for index in updated.indices where updated[index].origin == "local" && updated[index].bookUrl == url.absoluteString {
            updated[index].bookUrl = target.absoluteString
            updated[index].originName = target.lastPathComponent
        }
        guard await persist(updated) else {
            _ = try await localFiles.rename(target, to: url.lastPathComponent)
            throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库")
        }
        if let progress = pendingProgress.removeValue(forKey: url.absoluteString) {
            pendingProgress[target.absoluteString] = progress
            persistPendingProgress()
        }
        try? await chapterRepository.remove(bookURL: url.absoluteString)
        // 漫画 / PDF 的阅读设置按文件名存：跟着改名（以前改名后设置就丢了），有声书的播放缓存清掉重新解压。
        LocalBookArtifacts.move(from: url.absoluteString, to: target.absoluteString)
    }

    func deleteLocalFile(at url: URL) async throws {
        let staged: StagedLocalFile?
        if url.isFileURL,
           books.contains(where: { $0.origin == "local" && $0.bookUrl == url.absoluteString }),
           !FileManager.default.fileExists(atPath: url.path) {
            // Stale shelf paths can belong to a previous app container. Only
            // remove their metadata; existing files still require containment.
            staged = nil
        } else {
            staged = try await localFiles.stageRemoval(url)
        }
        guard await persist(books.filter { $0.bookUrl != url.absoluteString }) else {
            if let staged { try await localFiles.restore(staged) }
            throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库")
        }
        pendingProgress[url.absoluteString] = nil
        persistPendingProgress()
        try? await chapterRepository.remove(bookURL: url.absoluteString)
        // 文件管理里删、书架删都走这里：漫画 / PDF 的阅读设置、有声书解压的音频、EPUB 标注一起清掉。
        Self.removeLocalArtifacts(forBookURL: url.absoluteString)
        await removeAnnotations(bookURL: url.absoluteString)
        if let staged { try await localFiles.finishRemoval(staged) }
    }

    /// 按书库文件名存的附属数据（固定页阅读设置、有声书播放缓存）。只管本地文件。
    private static func removeLocalArtifacts(forBookURL bookURL: String) {
        guard let url = URL(string: bookURL), url.isFileURL else { return }
        LocalBookArtifacts.remove(forBookURL: bookURL)
    }

    func clearError() { errorMessage = nil }

    func clearUpdateMessage() { updateMessage = nil }

    func reportError(_ error: Error) { errorMessage = error.localizedDescription }

    @discardableResult
    private func persist(_ updated: [Book]) async -> Bool {
        // Publish before suspending so the next mutation sees the latest
        // shelf. Serialize disk writes to keep their order identical to it.
        books = updated
        bookSaveGeneration &+= 1
        let generation = bookSaveGeneration
        let previousSave = bookSaveTask
        let save = Task { @MainActor [weak self, repository] in
            _ = await previousSave?.value
            do {
                try await repository.save(updated)
                self?.persistedBooks = updated
                if self?.bookSaveGeneration == generation { self?.errorMessage = nil }
                return true
            } catch {
                if let self, bookSaveGeneration == generation {
                    books = persistedBooks
                    errorMessage = error.localizedDescription
                }
                return false
            }
        }
        bookSaveTask = save
        let succeeded = await save.value
        if bookSaveGeneration == generation { bookSaveTask = nil }
        return succeeded
    }

    @discardableResult
    private func persistGroups(_ updated: [BookGroup]) async -> Bool {
        groups = updated
        groupSaveGeneration &+= 1
        let generation = groupSaveGeneration
        let previousSave = groupSaveTask
        let save = Task { @MainActor [weak self, groupRepository] in
            _ = await previousSave?.value
            do {
                try await groupRepository.save(updated)
                self?.persistedGroups = updated
                if self?.groupSaveGeneration == generation { self?.errorMessage = nil }
                return true
            } catch {
                if let self, groupSaveGeneration == generation {
                    groups = persistedGroups
                    errorMessage = error.localizedDescription
                }
                return false
            }
        }
        groupSaveTask = save
        let succeeded = await save.value
        if groupSaveGeneration == generation { groupSaveTask = nil }
        return succeeded
    }
}

extension Book {
    /// 用户在「编辑书籍信息」里换过的封面优先，其次书源封面。
    var displayCoverUrl: String? {
        if let custom = customCoverUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty { return custom }
        return coverUrl
    }

    /// 用户改过的简介优先。
    var displayIntro: String? {
        if let custom = customIntro?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty { return custom }
        return intro
    }
}

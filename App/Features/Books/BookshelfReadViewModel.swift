import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

@MainActor
final class BookshelfReadViewModel: ObservableObject {
    @Published private(set) var chapters: [BookChapter] = []
    @Published private(set) var resolvedBook: Book?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    /// 打开时自动换了书源：阅读页用这个书源（没换时为 nil，用传进来的）。
    @Published private(set) var resolvedSource: BookSource?
    /// 自动换源横幅：正在换 / 已换到 X / 换源失败。
    @Published private(set) var autoSourceNotice: String?
    private let localService: LocalBookService
    private let updateCoordinator: BookUpdateCoordinator
    private let switchService: BookSourceSwitchService

    /// 自动换源的设置：书源库（打开时的全部书源）、是否打开、是否校验作者、换好后怎么存进书架。
    struct AutoSourceChange {
        var sources: [BookSource]
        var enabled: Bool
        var checkAuthor: Bool
        var persist: @MainActor (_ oldBookURL: String, _ replacement: Book) async -> Void
    }

    init(
        localService: LocalBookService = .init(),
        updateCoordinator: BookUpdateCoordinator = .init(repository: AppBookChapterRepository.live()),
        switchService: BookSourceSwitchService = .init(chapterRepository: AppBookChapterRepository.live())
    ) {
        self.localService = localService
        self.updateCoordinator = updateCoordinator
        self.switchService = switchService
    }

    func dismissAutoSourceNotice() { autoSourceNotice = nil }

    func load(book: Book, source: BookSource?, autoChange: AutoSourceChange? = nil) async {
        guard chapters.isEmpty, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        if book.origin == "local" {
            do {
                let report = try await Task.detached { [localService] in
                    try localService.loadChapters(book: book)
                }.value
                chapters = report.chapters
                resolvedBook = book
            } catch {
                errorMessage = error.localizedDescription
            }
            return
        }
        resolvedSource = source
        // 书源已删除或停用：打开了「自动换源」就先换一个能读的同名书源再打开。
        var failure: String?
        if let autoChange, autoChange.enabled, !autoChange.sources.isEmpty,
           ReaderAutoSourcePolicy.isUnavailable(source) {
            if await autoSwitch(book: book, excluding: Set([source?.id ?? book.origin]), autoChange) { return }
            failure = autoSourceNotice
        }
        let stored = await updateCoordinator.storedChapters(bookURL: book.bookUrl)
        if !stored.isEmpty, matchesReadingProgress(book, chapters: stored), source != nil || failure == nil {
            if let source { await warmCurrentChapter(book: book, chapters: stored, source: source) }
            chapters = stored
            resolvedBook = book
            return
        }
        guard let source else {
            errorMessage = failure.map { "\($0)。当前书籍的书源已不存在，请手动换源。" }
                ?? "目录与阅读进度不一致，且当前书籍的书源不存在。请先恢复或更换书源。"
            return
        }
        let report = await updateCoordinator.refresh(book: book, source: source)
        if report.refreshed, matchesReadingProgress(report.book, chapters: report.chapters) {
            await warmCurrentChapter(book: report.book, chapters: report.chapters, source: source)
            chapters = report.chapters
            resolvedBook = report.book
            return
        }
        // 目录读不出来：同样自动换源（已经试过的这次不再试）。
        if !report.refreshed, failure == nil, let autoChange, autoChange.enabled, !autoChange.sources.isEmpty,
           await autoSwitch(book: book, excluding: [source.id], autoChange) {
            return
        }
        let reason = report.diagnostics.first?.message ?? "目录刷新后仍与阅读进度不一致，请稍后重试。"
        if let notice = autoSourceNotice, notice.hasPrefix("自动换源失败") {
            errorMessage = "\(reason)\n\(notice)"
        } else {
            errorMessage = reason
        }
    }

    /// 自动换源：找第一个能读出目录和当前章正文的同名书源（打开「校验作者」时还要作者一致），
    /// 先存进书架再交给阅读页；阅读位置按章节名对上。
    private func autoSwitch(book: Book, excluding: Set<String>, _ autoChange: AutoSourceChange) async -> Bool {
        autoSourceNotice = "正在自动换源…"
        let found = await switchService.firstAvailableSource(
            for: book, sources: autoChange.sources, checkAuthor: autoChange.checkAuthor, excludingSourceIDs: excluding
        )
        guard !Task.isCancelled else { return false }
        guard let found else {
            ReaderAutoSourcePolicy.recordFailure(bookURL: book.bookUrl)
            autoSourceNotice = autoChange.checkAuthor
                ? "自动换源失败：没有找到书名和作者一致、能读的书源"
                : "自动换源失败：没有找到能读的同名书源"
            return false
        }
        await autoChange.persist(book.bookUrl, found.report.book)
        resolvedSource = found.source
        chapters = found.report.chapters
        resolvedBook = found.report.book
        autoSourceNotice = "已换到「\(found.source.bookSourceName)」"
        return true
    }

    /// 打开书前先把当前章读进缓存（已缓存就是一次读盘），阅读页一出现就是正文，
    /// 不再先出一页「正在打开本章」的加载圈（参考应用都是直接出正文）。
    /// 最多等 4 秒，网络太慢时仍照常进入阅读页，由阅读页继续加载。
    private func warmCurrentChapter(book: Book, chapters: [BookChapter], source: BookSource) async {
        guard !chapters.isEmpty else { return }
        let index = min(max(book.durChapterIndex, 0), chapters.count - 1)
        let chapter = chapters[index]
        guard !chapter.isVolume else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = await ChapterContentCoordinator().load(book: book, chapter: chapter, source: source)
            }
            group.addTask { try? await Task.sleep(nanoseconds: 4_000_000_000) }
            await group.next()
            group.cancelAll()
        }
    }

    private func matchesReadingProgress(_ book: Book, chapters: [BookChapter]) -> Bool {
        guard book.totalChapterNum == 0 || book.totalChapterNum == chapters.count else { return false }
        guard let title = book.durChapterTitle, !title.isEmpty else { return true }
        return chapters.indices.contains(book.durChapterIndex)
            && chapters[book.durChapterIndex].title == title
    }
}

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
    private let localService: LocalBookService
    private let updateCoordinator: BookUpdateCoordinator

    init(
        localService: LocalBookService = .init(),
        updateCoordinator: BookUpdateCoordinator = .init(repository: AppBookChapterRepository.live())
    ) {
        self.localService = localService
        self.updateCoordinator = updateCoordinator
    }

    func load(book: Book, source: BookSource?) async {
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
        let stored = await updateCoordinator.storedChapters(bookURL: book.bookUrl)
        if !stored.isEmpty, matchesReadingProgress(book, chapters: stored) {
            if let source { await warmCurrentChapter(book: book, chapters: stored, source: source) }
            chapters = stored
            resolvedBook = book
            return
        }
        guard let source else {
            errorMessage = "目录与阅读进度不一致，且当前书籍的书源不存在。请先恢复或更换书源。"
            return
        }
        let report = await updateCoordinator.refresh(book: book, source: source)
        if report.refreshed, matchesReadingProgress(report.book, chapters: report.chapters) {
            await warmCurrentChapter(book: report.book, chapters: report.chapters, source: source)
            chapters = report.chapters
            resolvedBook = report.book
        } else {
            errorMessage = report.diagnostics.first?.message ?? "目录刷新后仍与阅读进度不一致，请稍后重试。"
        }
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

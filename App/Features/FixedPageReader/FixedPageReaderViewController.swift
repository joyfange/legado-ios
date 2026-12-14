// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Features/FixedPageReader/FixedPageReaderViewController.swift (the single-chapter document path
// used for local PDFs: absolute page numbers, the table of contents as jump targets, position saving);
// adapted for 墨卷 (Legado iOS): local comics read the same way, with their sub-folders as the table of contents.
// See THIRD_PARTY_NOTICES.md.

import Combine
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

// MARK: - Fixed page reader container
//
// 持有当前的模式阅读器（翻页或条漫），读出这本书的全部页面，保存进度，通过 `FixedPageReaderState`
// 和 SwiftUI 的菜单互通。整本书是一个「文档」：页码是全书的绝对页码，目录（漫画的子文件夹、PDF 的书签）只是跳转点，
// 翻页时不会在章节边界重新加载。

final class FixedPageReaderViewController: UIViewController, FixedPageReaderContainer {
    private let fileURL: URL
    private let kind: LocalFixedPageBook.Kind
    private let bookURL: String
    private let bookTitle: String
    private let state: FixedPageReaderState
    private let initialPage: Int
    /// 保存进度：页码（全书，从 0 开始）、总页数、这一页的标题。
    private let onSavePosition: (Int, Int, String) -> Void

    private var configuration: FixedPageReaderConfiguration
    private(set) var reader: (any FixedPageModeReader)?
    private var pages: [FixedPage] = []
    private var sections: [LocalFixedPageSection] = []
    private var loadToken = UUID()
    private var saveTask: Task<Void, Never>?
    /// 页面已经显示过。之前没有自己的位置可存（还在加载时关掉，不能把第 0 页存进去盖掉原来的进度）。
    private var hasShownPages = false
    private var currentPage = 0
    private let targetWidthSource = FixedPageTargetWidth()
    var targetWidth: CGFloat { targetWidthSource.value }
    /// 菜单可能由这里和 SwiftUI 两边改，阅读器跟着状态走。
    private var controlsObservation: AnyCancellable?

    init(fileURL: URL, kind: LocalFixedPageBook.Kind, bookURL: String, bookTitle: String, initialPage: Int,
         state: FixedPageReaderState, onSavePosition: @escaping (Int, Int, String) -> Void) {
        self.fileURL = fileURL
        self.kind = kind
        self.bookURL = bookURL
        self.bookTitle = bookTitle
        self.initialPage = max(0, initialPage)
        self.state = state
        self.onSavePosition = onSavePosition
        self.configuration = FixedPageBookSettingsStore.effectiveConfiguration(for: bookURL, isManga: kind == .comic)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        // 关掉书时放掉解码好的页面和打开的文档（漫画页、PDF 页是阅读器占内存最多的东西）。
        Task {
            await PDFPageRasterizer.shared.purge()
            await LocalMangaArchiveReader.shared.close()
            await MainActor.run { FixedPageImageLoader.purge() }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        NotificationCenter.default.addObserver(self, selector: #selector(saveBeforeResigningActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)

        state.onJumpToPage = { [weak self] page in self?.showPage(page) }
        state.onSelectChapter = { [weak self] index in self?.jumpToSection(at: index) }
        state.onSetConfiguration = { [weak self] configuration in self?.changeConfiguration(configuration) }
        state.onNextChapter = { [weak self] in self?.loadNextSection() }
        state.onPrevChapter = { [weak self] in self?.loadPreviousSection() }
        state.onStopAutoScroll = { [weak self] in self?.reader?.stopAutoScroll() }
        state.onToggleAutoScroll = { [weak self] in self?.reader?.toggleAutoScroll() }
        state.pageTitle = { [weak self] page in
            guard let self else { return "第 \(page + 1) 页" }
            return LocalFixedPageBook.pageTitle(page: page, kind: self.kind, sections: self.sections)
        }
        state.onReload = { [weak self] in
            guard let self else { return }
            self.loadDocument(startPage: self.hasShownPages ? self.currentPage : self.initialPage)
        }

        installReader()
        controlsObservation = state.$showControls
            .removeDuplicates()
            .sink { [weak self] shown in self?.reader?.setControlsShown(shown) }
        // SwiftUI 正在更新视图时加载这个视图控制器：这时改 state 就是在视图更新中发布变化。下一轮主线程再写。
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.state.configuration = self.configuration
            self.state.isManga = self.kind == .comic
            self.state.followsDefault = !FixedPageBookSettingsStore.hasConfiguration(for: self.bookURL)
            self.state.chapterTitle = self.bookTitle
            self.loadDocument(startPage: self.initialPage)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 解码宽度跟着视图（分屏、旋转），不是屏幕宽度。
        if view.bounds.width > 0, view.bounds.width != targetWidthSource.value {
            targetWidthSource.value = view.bounds.width
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        saveTask?.cancel()
        savePosition(page: currentPage)
    }

    @objc private func saveBeforeResigningActive() {
        // 离开前台后可能直接被系统结束：马上存，不等延时保存。
        guard hasShownPages else { return }
        saveTask?.cancel()
        savePosition(page: currentPage)
    }

    private func savePosition(page: Int) {
        guard hasShownPages, !pages.isEmpty else { return }
        let page = min(max(0, page), pages.count - 1)
        onSavePosition(page, pages.count, LocalFixedPageBook.pageTitle(page: page, kind: kind, sections: sections))
    }

    private func scheduleSave(page: Int) {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            // 翻页时合并保存。
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled else { return }
            self.savePosition(page: page)
        }
    }

    // MARK: Reader installation

    private func installReader() {
        reader?.stopAutoScroll()
        reader?.willMove(toParent: nil)
        reader?.view.removeFromSuperview()
        reader?.removeFromParent()

        let newReader: any FixedPageModeReader = configuration.layout == .paged
            ? FixedPagePagedViewController(configuration: configuration, targetWidth: targetWidthSource)
            : FixedPageWebtoonViewController(configuration: configuration, targetWidth: targetWidthSource)
        newReader.container = self
        newReader.setControlsShown(state.showControls)
        addChild(newReader)
        newReader.view.frame = view.bounds
        newReader.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(newReader.view, at: 0)
        newReader.didMove(toParent: self)
        reader = newReader
    }

    // MARK: Document loading

    private struct LoadedDocument: Sendable {
        var pages: [FixedPage]
        var sections: [LocalFixedPageSection]
        /// PDF 有文字层（可以搜索、朗读）。
        var hasTextLayer = false
    }

    private enum LoadError: Error {
        case empty
    }

    private func loadDocument(startPage: Int) {
        let token = UUID()
        loadToken = token
        state.isLoading = true
        state.errorMessage = nil
        let fileURL = fileURL
        let kind = kind
        let detectsWidePages = configuration.layout == .paged && configuration.splitWideImages
        Task { [weak self] in
            let result: Result<LoadedDocument, Error>
            do {
                result = .success(try await Self.readDocument(fileURL: fileURL, kind: kind, detectsWidePages: detectsWidePages))
            } catch {
                result = .failure(error)
            }
            guard let self, self.loadToken == token else { return }
            self.state.isLoading = false
            switch result {
            case .failure(let error):
                self.state.errorMessage = Self.message(for: error, kind: kind)
            case .success(let document):
                self.show(document, startPage: startPage)
            }
        }
    }

    private static func message(for error: Error, kind: LocalFixedPageBook.Kind) -> String {
        if error is LoadError {
            return kind == .pdf ? "PDF 中没有页面" : "这个压缩包里没有可读的图片"
        }
        return (error as? LocalizedError)?.errorDescription ?? "无法读取这本书的页面"
    }

    /// 在后台读出全部页面和目录。
    private nonisolated static func readDocument(fileURL: URL, kind: LocalFixedPageBook.Kind,
                                                 detectsWidePages: Bool) async throws -> LoadedDocument {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { throw LocalBookError.missingFile }
        switch kind {
        case .comic:
            let reader = LocalMangaArchiveReader.shared
            let paths = try await reader.imageEntryPaths(in: fileURL)
            guard !paths.isEmpty else { throw LoadError.empty }
            let sections = LocalMangaArchive.chapters(forImagePaths: paths)
            var pages: [FixedPage] = []
            pages.reserveCapacity(paths.count)
            for (index, path) in paths.enumerated() {
                var page = FixedPage(id: index, renderSource: .archiveImage(archiveURL: fileURL, entryPath: path))
                if detectsWidePages, let size = try? await reader.imagePixelSize(entryPath: path, in: fileURL), size.height > 0 {
                    page.isWide = size.width / size.height >= 1.15
                }
                pages.append(page)
            }
            return LoadedDocument(pages: pages, sections: sections)
        case .pdf:
            let rasterizer = PDFPageRasterizer.shared
            let count = await rasterizer.pageCount(fileURL: fileURL)
            guard count > 0 else {
                // 打不开时说清楚原因（密码、损坏）。
                _ = try LocalPDFArchive.openDocument(at: fileURL)
                throw LoadError.empty
            }
            let sections = await rasterizer.sections(fileURL: fileURL)
            let ratios = detectsWidePages ? await rasterizer.aspectRatios(fileURL: fileURL) : []
            let pages = (0..<count).map { index -> FixedPage in
                var page = FixedPage(id: index, renderSource: .pdf(fileURL: fileURL, pageIndex: index))
                if ratios.indices.contains(index) { page.isWide = ratios[index] >= 1.15 }
                return page
            }
            let hasTextLayer = await rasterizer.hasTextLayer(fileURL: fileURL)
            return LoadedDocument(pages: pages, sections: sections, hasTextLayer: hasTextLayer)
        }
    }

    private func show(_ document: LoadedDocument, startPage: Int) {
        guard !document.pages.isEmpty else {
            state.errorMessage = kind == .pdf ? "PDF 中没有页面" : "这个压缩包里没有可读的图片"
            return
        }
        pages = document.pages
        sections = document.sections
        // 还没排过版（宽度是 0）时先用视图或屏幕的宽度：宽度 0 时 PDF 页画不出来、漫画页按原尺寸解码。
        if targetWidthSource.value <= 0 {
            targetWidthSource.value = view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width
        }
        let start = max(0, min(startPage, pages.count - 1))
        currentPage = start
        // 没有目录时菜单不显示「目录」按钮。
        state.chapterListItems = sections.enumerated().map { offset, section in
            FixedPageChapterListItem(index: offset, title: section.title)
        }
        state.totalPages = pages.count
        state.hasTextLayer = document.hasTextLayer
        reader?.setPages(pages, startPage: start)
        hasShownPages = true
        syncSection(forPage: start)
        prefetchPages(after: start)
    }

    // MARK: Sections (table of contents)

    /// 顶部标题和目录里的勾跟着当前页所在的那一节。
    private func syncSection(forPage page: Int) {
        guard !sections.isEmpty else {
            if state.chapterTitle != bookTitle { state.chapterTitle = bookTitle }
            return
        }
        // 第一节之前（PDF 的封面、前言常常不在书签里）：标题是书名，目录里不打勾。
        guard let index = LocalFixedPageBook.sectionIndex(forPage: page, sections: sections) else {
            if state.currentChapterIndex != -1 { state.currentChapterIndex = -1 }
            if state.chapterTitle != bookTitle { state.chapterTitle = bookTitle }
            return
        }
        let title = sections[index].title.trimmingCharacters(in: .whitespacesAndNewlines)
        if state.currentChapterIndex != index { state.currentChapterIndex = index }
        if state.chapterTitle != title { state.chapterTitle = title }
    }

    private func jumpToSection(at index: Int) {
        guard sections.indices.contains(index) else { return }
        jump(toSectionStart: sections[index].startPage)
    }

    private func jump(toSectionStart page: Int) {
        showPage(page)
        syncSection(forPage: page)
    }

    private func loadNextSection() {
        guard let start = LocalFixedPageBook.nextSectionStart(after: currentPage, sections: sections) else { return }
        jump(toSectionStart: start)
    }

    private func loadPreviousSection() {
        // 已经过了这一节的第一页：先回到这一节开头。
        guard let start = LocalFixedPageBook.previousSectionStart(before: currentPage, sections: sections) else { return }
        jump(toSectionStart: start)
    }

    // MARK: Configuration

    static func differsOnlyInAutoScrollSpeed(_ old: FixedPageReaderConfiguration, _ new: FixedPageReaderConfiguration) -> Bool {
        var probe = old
        probe.autoScrollSpeed = new.autoScrollSpeed
        return probe == new && old != new
    }

    private func changeConfiguration(_ newConfiguration: FixedPageReaderConfiguration) {
        let old = configuration
        guard newConfiguration != old else { return }
        configuration = newConfiguration
        FixedPageBookSettingsStore.setConfiguration(newConfiguration, for: bookURL)
        state.configuration = newConfiguration
        state.followsDefault = false
        if Self.differsOnlyInAutoScrollSpeed(old, newConfiguration) {
            // 拖动速度滑杆每一格都会改一次；每次都重建阅读器会停掉正在进行的自动滚动。
            reader?.setAutoScrollSpeed(newConfiguration.autoScrollSpeed)
            return
        }
        let page = currentPage
        installReader()
        let needsWideDetection = newConfiguration.layout == .paged && newConfiguration.splitWideImages
            && !(old.layout == .paged && old.splitWideImages)
        if needsWideDetection || pages.isEmpty {
            loadDocument(startPage: page)
        } else {
            reader?.setPages(pages, startPage: page)
            syncSection(forPage: page)
        }
    }

    // MARK: FixedPageReaderContainer

    func reader(didMoveToPage page: Int, total: Int) {
        guard !pages.isEmpty else { return }
        let page = min(max(0, page), pages.count - 1)
        let moved = page != currentPage
        currentPage = page
        state.currentPage = page
        state.totalPages = pages.count
        syncSection(forPage: page)
        guard hasShownPages else { return }
        scheduleSave(page: page)
        if moved { state.onPageChanged?() }
        prefetchPages(after: page)
    }

    /// 在当前章里显示第 `page` 页。
    private func showPage(_ page: Int) {
        guard !pages.isEmpty else { return }
        reader?.goToPage(min(max(0, page), pages.count - 1), animated: false)
    }

    /// 整本书是一个文档：「下一章 / 上一章」是目录里的下一节 / 上一节。
    func readerRequestsNextChapter() { loadNextSection() }
    func readerRequestsPreviousChapter() { loadPreviousSection() }
    func readerToggleControls() { state.showControls.toggle() }

    @discardableResult
    func readerHideControlsForPageTurn() -> Bool {
        // 翻页收起菜单。开着旁白（VoiceOver）时菜单留着：页面是图片，没有别的东西能聚焦。
        guard state.showControls, !UIAccessibility.isVoiceOverRunning else { return false }
        state.showControls = false
        return true
    }

    func readerAutoScrollStateChanged(_ isActive: Bool) { state.isAutoScrolling = isActive }
    func readerContentScrollingChanged(_ isScrolling: Bool) { state.isContentScrolling = isScrolling }

    func readerShowTableOfContents() {
        reader?.stopAutoScroll()
        state.showChapterList = true
    }

    func readerToggleBookmark() {
        state.onToggleBookmark?()
    }

    // MARK: Prefetching

    private func prefetchPages(after page: Int) {
        let start = page + 1
        // PDF 页每页好几 MB、要自己画，只预备 2 页；漫画页预备 5 页。
        let lookahead = kind == .pdf ? 2 : 5
        let end = min(start + lookahead, pages.count)
        guard start < end else { return }
        let upcoming = Array(pages[start..<end])
        let landscape = view.bounds.width > view.bounds.height
        let showsTwoPages = configuration.layout == .paged
            && (configuration.pageSpreadLayout == .double || (configuration.pageSpreadLayout == .auto && landscape))
        let width = showsTwoPages ? targetWidth / 2 : targetWidth
        let renderScale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
        FixedPageImageLoader.prefetch(upcoming, targetWidth: width, renderScale: renderScale,
                                      cropBorders: configuration.cropBorders)
    }
}

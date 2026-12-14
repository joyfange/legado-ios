// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Features/FixedPageReader/FixedPageReaderView.swift (state, controls, settings, table of contents)
// and FixedPageAutoScrollButton.swift; adapted for 墨卷 (Legado iOS): iOS 15 SwiftUI (the controls are drawn
// over the page instead of living in the iOS 16 toolbar), simplified Chinese text. See THIRD_PARTY_NOTICES.md.

import Combine
import SwiftUI
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

// MARK: - Fixed page reader (SwiftUI entry)
//
// 全屏承载 UIKit 的 `FixedPageReaderViewController`，上面叠 SwiftUI 的菜单。两边通过 `FixedPageReaderState` 共享状态。

@MainActor
final class FixedPageReaderState: ObservableObject {
    @Published var chapterTitle: String = ""
    @Published var chapterListItems: [FixedPageChapterListItem] = []
    @Published var currentChapterIndex: Int = 0
    @Published var currentPage: Int = 0
    @Published var totalPages: Int = 0
    @Published var configuration: FixedPageReaderConfiguration = .recommendedDefault(for: .rtl)
    /// 漫画（设置里显示「漫画默认模式」）；否则是 PDF（显示「PDF 默认模式」）。
    @Published var isManga: Bool = true
    /// 这本书还没单独选过阅读模式：按默认模式打开，改默认模式时它也跟着改。
    @Published var followsDefault: Bool = false
    @Published var isLoading: Bool = true
    @Published var errorMessage: String?
    /// 书打开时菜单收起；开着旁白（VoiceOver）时页面是图片、没有能聚焦的东西，菜单一直留着。
    @Published var showControls: Bool = UIAccessibility.isVoiceOverRunning
    @Published var showChapterList: Bool = false
    @Published var isAutoScrolling: Bool = false
    /// 页面在动（手指、惯性、自动滚动），自动滚动按钮变淡。
    @Published var isContentScrolling: Bool = false
    /// PDF 有文字层：底栏显示「朗读」「搜索」（墨卷）。
    @Published var hasTextLayer: Bool = false
    /// 封面按钮展开的书籍操作卡片（墨卷，和文字阅读页一样）。
    @Published var showBookActions: Bool = false
    /// 阅读页上方的一行提示（墨卷）。
    @Published var notice: String?

    // 由容器设置的动作。
    var onJumpToPage: ((Int) -> Void)?
    var onSelectChapter: ((Int) -> Void)?
    var onSetConfiguration: ((FixedPageReaderConfiguration) -> Void)?
    var onNextChapter: (() -> Void)?
    var onPrevChapter: (() -> Void)?
    var onReload: (() -> Void)?
    var onToggleAutoScroll: (() -> Void)?
    var onStopAutoScroll: (() -> Void)?
    /// 翻到了另一页（记阅读时长用）。
    var onPageChanged: (() -> Void)?
    /// 自定义点击区域里的「添加 / 取消书签」（阅读页提供）。
    var onToggleBookmark: (() -> Void)?
    /// 这一页记进书架、书签的标题（「章名 · 第 n 页」）。
    var pageTitle: ((Int) -> String)?

    private var noticeTask: Task<Void, Never>?

    func showNotice(_ text: String) {
        noticeTask?.cancel()
        notice = text
        noticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
}

struct FixedPageChapterListItem: Identifiable, Equatable {
    let index: Int
    let title: String
    var id: Int { index }
}

/// 漫画（CBZ / ZIP）和 PDF 的阅读页。`initialPage` 为 nil 时从书架记录的进度开始。
struct FixedPageReaderView: View {
    let book: Book
    var initialPage: Int? = nil

    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var state = FixedPageReaderState()
    @AppStorage("fixedPage.autoScrollButton") private var autoScrollButton = false
    @AppStorage("fixedPage.autoScrollButtonPosition") private var autoScrollButtonPosition = FixedPageAutoScrollButtonPosition.right.rawValue
    @AppStorage("enableReadRecord") private var enableReadRecord = true
    @AppStorage("readerKeepScreenOn") private var keepScreenOn = false
    // 墨卷：和文字阅读页共用的亮度、屏幕方向（阅读设置「显示 › 屏幕设置」里的同一组设置）。
    @AppStorage("readerBrightness") private var storedBrightness = 0.0
    @AppStorage("screenOrientation") private var screenOrientation = "0"
    @State private var brightnessBeforeReading = Double(UIScreen.main.brightness)
    @State private var appliesReaderBrightness = false
    @State private var showsSettings = false
    @State private var showsSearch = false
    @State private var showsBookmarks = false
    @State private var isSavingBookmark = false
    @StateObject private var speechSession = FixedPageSpeechSession()
    @ObservedObject private var speech = ReaderSpeechController.shared
    @State private var exporter = BookFileExporter()

    private var storedBook: Book {
        library.books.first { $0.bookUrl == book.bookUrl } ?? book
    }

    var body: some View {
        readerStack
        .animation(.easeOut(duration: 0.2), value: state.showControls)
        .animation(.easeOut(duration: 0.2), value: state.notice)
        .navigationBarHidden(true)
        .statusBar(hidden: !state.showControls)
        .modifier(FixedPageHomeIndicatorModifier(hidden: !state.showControls))
        .background {
            // 整页打开时：从屏幕左边缘向右滑合上书（和文字阅读页一样）。
            ReaderEdgeSwipeDismiss(
                isEnabled: !state.showChapterList,
                bookURL: book.bookUrl,
                coverAddress: book.displayCoverUrl,
                canClose: { true },
                close: closeWithoutAnimation
            )
            .frame(width: 0, height: 0)
        }
        .onAppear {
            LegadoCrashLog.mark("固定页阅读器打开《\(book.name)》")
            activity.beginReading(book)
            ReaderAutoResume.readerOpened(book)
            UIApplication.shared.isIdleTimerDisabled = keepScreenOn
            beginScreenSettings()
            state.onToggleBookmark = { toggleBookmark() }
            state.onPageChanged = {
                guard UserDefaults.standard.object(forKey: "enableReadRecord") as? Bool ?? true else { return }
                let current = book
                // 翻页的记录晚于关页 / 退到后台才执行时不再重新开始计时。
                Task { await activity.checkpointIfReading(current) }
            }
        }
        .onDisappear {
            activity.cancelReading(book)
            ReaderAutoResume.readerClosed(book)
            state.onToggleBookmark = nil
            UIApplication.shared.isIdleTimerDisabled = false
            state.onStopAutoScroll?()
            // 朗读跟着这本书：关掉阅读页就停（不做文字阅读页那种后台接着读）。
            speechSession.stop()
            endScreenSettings()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { activity.beginReading(book) } else { activity.cancelReading(book) }
            // 离开前台时把屏幕亮度还给系统，回来再调回阅读亮度（和文字阅读页一样）。
            if appliesReaderBrightness {
                UIScreen.main.brightness = CGFloat(phase == .active ? storedBrightness : brightnessBeforeReading)
            }
        }
        .onChange(of: storedBrightness) { _ in applyStoredBrightness() }
        .onChange(of: screenOrientation) { value in ReaderScreenOrientation.apply(value) }
        .onChange(of: keepScreenOn) { isOn in
            UIApplication.shared.isIdleTimerDisabled = isOn || state.isAutoScrolling
        }
        .onChange(of: state.isLoading) { loading in
            // 页面或出错页已经装好：开书动画可以收尾了。
            if !loading { ReaderOpenSignal.ready = true }
        }
        .onChange(of: state.showControls) { shown in
            // 菜单收起时书籍操作卡片一起收起，下次打开菜单不会还挂着。
            if !shown { state.showBookActions = false }
        }
        .onChange(of: state.showChapterList) { shown in
            if shown { state.onStopAutoScroll?() }
        }
        .onChange(of: autoScrollButton) { isOn in
            // 设置里关掉了：按钮没了，就停掉自动滚动。
            if !isOn { state.onStopAutoScroll?() }
        }
        .onChange(of: state.isAutoScrolling) { scrolling in
            UIApplication.shared.isIdleTimerDisabled = keepScreenOn || scrolling
        }
        // 菜单收起时开了旁白：菜单是唯一的出口。
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
            if UIAccessibility.isVoiceOverRunning { state.showControls = true }
        }
        .sheet(isPresented: $state.showChapterList) {
            FixedPageChapterListView(state: state) { state.showChapterList = false }
        }
        .background { toolSheets }
    }

    /// 读书时的主画面：页面、加载圈、出错页、朗读胶囊、菜单、提示、自动滚动按钮。
    private var readerStack: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let fileURL = LocalFixedPageBook.fileURL(of: book), let kind = LocalFixedPageBook.kind(of: fileURL) {
                FixedPageReaderRepresentable(
                    fileURL: fileURL,
                    kind: kind,
                    bookURL: book.bookUrl,
                    bookTitle: book.name,
                    initialPage: initialPage ?? storedBook.durChapterIndex,
                    state: state,
                    onSavePosition: savePosition
                )
                .ignoresSafeArea()
            } else {
                Color.clear.onAppear { state.isLoading = false; state.errorMessage = "这本书不是漫画或 PDF" }
            }

            if state.isLoading {
                ProgressView().progressViewStyle(.circular).tint(.white).scaleEffect(1.4)
            }
            if let message = state.errorMessage {
                errorView(message)
            }
            if isReadingAloud {
                FixedPageSpeechCapsule(page: speechSession.page, isPaused: speech.isPaused,
                                       raised: state.showControls,
                                       onTogglePause: { speech.togglePause() },
                                       onStop: { speechSession.stop() })
                    .transition(.opacity)
            }
            if state.showControls {
                FixedPageReaderControlsOverlay(
                    state: state,
                    book: storedBook,
                    isBookmarked: !bookmarksOnCurrentPage.isEmpty,
                    isReadingAloud: isReadingAloud,
                    actions: chromeActions
                )
                .transition(.opacity)
            }
            if let notice = state.notice {
                Text(notice)
                    .font(.subheadline)
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, state.showControls ? 64 : 12)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            if state.configuration.layout == .continuousVerticalScroll, autoScrollButton, state.errorMessage == nil {
                FixedPageAutoScrollButton(
                    isAutoScrolling: state.isAutoScrolling,
                    isContentScrolling: state.isContentScrolling,
                    position: FixedPageAutoScrollButtonPosition(rawValue: autoScrollButtonPosition) ?? .right,
                    action: { state.onToggleAutoScroll?() }
                )
                .transition(.opacity)
            }
        }
    }

    /// 设置、搜索、书签的弹出页（墨卷）。
    @ViewBuilder private var toolSheets: some View {
        // 每个 sheet 挂在自己的空视图上：iOS 15 一个视图上挂多个 sheet 时只有最后一个能弹出。
        Color.clear
            .sheet(isPresented: $showsSettings) {
                FixedPageReaderSettingsView(state: state) { showsSettings = false }
            }
        Color.clear
            .sheet(isPresented: $showsSearch) {
                if let fileURL = LocalFixedPageBook.fileURL(of: book) {
                    FixedPageSearchView(fileURL: fileURL) { page in
                        showsSearch = false
                        state.showControls = false
                        state.onJumpToPage?(page)
                    } onClose: { showsSearch = false }
                }
            }
        Color.clear
            .sheet(isPresented: $showsBookmarks) {
                FixedPageBookmarksView(book: storedBook, totalPages: state.totalPages) { page in
                    showsBookmarks = false
                    state.onJumpToPage?(page)
                } onClose: { showsBookmarks = false }
                .environmentObject(activity)
            }
    }

    // MARK: 墨卷：菜单动作（书签、分享、搜索、朗读）

    private var chromeActions: FixedPageReaderChromeActions {
        FixedPageReaderChromeActions(
            close: close,
            showSettings: { showsSettings = true },
            toggleSpeech: toggleSpeech,
            showSearch: {
                state.onStopAutoScroll?()
                showsSearch = true
            },
            showBookmarks: { showsBookmarks = true },
            toggleBookmark: toggleBookmark,
            share: shareOriginalFile
        )
    }

    private var isReadingAloud: Bool {
        speechSession.ownsSpeech && speech.isActive
    }

    /// 这一页上的书签（固定页书的书签按页记：章节序号就是页码）。
    private var bookmarksOnCurrentPage: [Bookmark] {
        let page = state.currentPage
        return activity.bookmarks(for: storedBook).filter { $0.chapterIndex == page }
    }

    private func toggleBookmark() {
        guard !isSavingBookmark, state.totalPages > 0 else { return }
        let existing = bookmarksOnCurrentPage
        isSavingBookmark = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if !existing.isEmpty {
            Task {
                defer { isSavingBookmark = false }
                await activity.removeBookmarks(existing)
                state.showNotice("已取消书签")
            }
            return
        }
        let page = state.currentPage
        let current = storedBook
        let title = state.pageTitle?(page) ?? "第 \(page + 1) 页"
        let chapter = BookChapter(url: "page:\(page)", title: title, bookUrl: current.bookUrl, index: page)
        let fileURL = LocalFixedPageBook.fileURL(of: current)
        let isPDF = fileURL.map { LocalFixedPageBook.kind(of: $0) == .pdf } ?? false
        Task {
            defer { isSavingBookmark = false }
            // PDF 有文字时记下这一页开头的文字当摘录。
            var excerpt = ""
            if isPDF, let fileURL {
                excerpt = await PDFPageRasterizer.shared.pageText(fileURL: fileURL, page: page) ?? ""
            }
            await activity.addBookmark(book: current, chapter: chapter, position: 0, content: excerpt)
            state.showNotice("已添加书签")
        }
    }

    /// 把书库里的原文件（CBZ / ZIP / PDF）复制一份给系统分享面板：存到「文件」、用别的 App 打开、发给别人。
    private func shareOriginalFile() {
        guard let fileURL = LocalFixedPageBook.fileURL(of: storedBook) else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            state.showNotice("本地书文件已丢失")
            return
        }
        state.onStopAutoScroll?()
        let fileExporter = exporter
        let filename = storedBook.name + "." + fileURL.pathExtension.lowercased()
        Task {
            do {
                let file = try await fileExporter.originalFile(fileURL, filename: filename)
                SystemPresenter.share([file.url]) {
                    Task { try? await fileExporter.discard(file) }
                }
            } catch {
                state.showNotice("分享失败：\(error.localizedDescription)")
            }
        }
    }

    private func toggleSpeech() {
        if isReadingAloud {
            speechSession.stop()
            return
        }
        guard let fileURL = LocalFixedPageBook.fileURL(of: storedBook) else { return }
        state.onStopAutoScroll?()
        state.showControls = false
        let readerState = state
        speechSession.onShowPage = { page in
            if readerState.currentPage != page { readerState.onJumpToPage?(page) }
        }
        speechSession.onNotice = { text in readerState.showNotice(text) }
        speechSession.start(book: storedBook, fileURL: fileURL, page: readerState.currentPage, pageCount: readerState.totalPages,
                            pageTitle: { page in readerState.pageTitle?(page) ?? "第 \(page + 1) 页" })
    }

    // MARK: 墨卷：亮度、屏幕方向（和文字阅读页共用设置）

    private func beginScreenSettings() {
        brightnessBeforeReading = Double(UIScreen.main.brightness)
        applyStoredBrightness()
        ReaderScreenOrientation.apply(screenOrientation)
    }

    private func applyStoredBrightness() {
        // 0 表示跟随系统亮度。
        if storedBrightness > 0.05 {
            appliesReaderBrightness = true
            UIScreen.main.brightness = CGFloat(storedBrightness)
        } else if appliesReaderBrightness {
            appliesReaderBrightness = false
            UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
        }
    }

    private func endScreenSettings() {
        if appliesReaderBrightness {
            appliesReaderBrightness = false
            UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
        }
        ReaderScreenOrientation.restoreApplicationDefault()
    }

    private func savePosition(page: Int, total: Int, title: String) {
        let current = book
        let chapter = BookChapter(url: "page:\(page)", title: title, bookUrl: current.bookUrl, index: page)
        Task { await library.updateProgress(for: current, chapter: chapter) }
    }

    private func close() {
        state.onStopAutoScroll?()
        if !ReaderBookCloser.close() { dismiss() }
    }

    private func closeWithoutAnimation() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { dismiss() }
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 16) {
            Text(message)
                .foregroundColor(.white)
                .font(.body)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            HStack(spacing: 24) {
                Button("重试") {
                    state.errorMessage = nil
                    state.onReload?()
                }
                .font(.body.weight(.semibold))
                Button("返回") { close() }
                    .font(.body)
            }
            .foregroundColor(ReadingTheme.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 从书架打开漫画、PDF、本地有声书：本地书文件不在记录的位置（应用更新后沙盒路径变了）时，先在书库目录里找回来再打开。
struct FixedPageBookshelfEntry: View {
    let book: Book
    @EnvironmentObject private var library: BookLibraryModel
    @State private var resolved: Book?

    init(book: Book) {
        self.book = book
        let exists = URL(string: book.bookUrl).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        _resolved = State(initialValue: exists ? book : nil)
    }

    var body: some View {
        Group {
            if let resolved {
                if LocalAudiobook.isAudiobook(resolved) {
                    LocalAudiobookPlayerView(book: resolved)
                } else {
                    FixedPageReaderView(book: resolved)
                }
            } else {
                Color.black.ignoresSafeArea()
                    .navigationBarHidden(true)
            }
        }
        .task {
            guard resolved == nil else { return }
            var target = book
            let moved = await library.relocateLocalBooks()
            if let new = moved[book.bookUrl], let found = library.books.first(where: { $0.bookUrl == new }) {
                target = found
            }
            // 找不到也照样打开：阅读页显示「本地书文件已丢失」和返回按钮。
            resolved = target
        }
    }
}

/// 菜单收起时一起藏起底部横条（iOS 16 起）。
private struct FixedPageHomeIndicatorModifier: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.persistentSystemOverlays(hidden ? .hidden : .automatic)
        } else {
            content
        }
    }
}

// MARK: - UIKit bridge

private struct FixedPageReaderRepresentable: UIViewControllerRepresentable {
    let fileURL: URL
    let kind: LocalFixedPageBook.Kind
    let bookURL: String
    let bookTitle: String
    let initialPage: Int
    let state: FixedPageReaderState
    let onSavePosition: (Int, Int, String) -> Void

    func makeUIViewController(context: Context) -> FixedPageReaderViewController {
        FixedPageReaderViewController(fileURL: fileURL, kind: kind, bookURL: bookURL, bookTitle: bookTitle,
                                      initialPage: initialPage, state: state, onSavePosition: onSavePosition)
    }

    func updateUIViewController(_ uiViewController: FixedPageReaderViewController, context: Context) {}
}

// MARK: - Controls overlay
//
// 墨卷：菜单的样子和文字阅读页（EPUB）一样——顶部是悬浮的玻璃按钮（返回 / 书名章节胶囊 / 封面），
// 轻点封面展开书籍操作卡片；底部是一张玻璃卡片：章节名和页码、「‹ 进度 ›」、目录 · 朗读 · 搜索 · 设置。
// 固定页阅读器的底色是黑的，玻璃一直按深色画。

/// 菜单里除了翻页以外的动作，由阅读页提供。
struct FixedPageReaderChromeActions {
    var close: () -> Void
    var showSettings: () -> Void
    var toggleSpeech: () -> Void
    var showSearch: () -> Void
    var showBookmarks: () -> Void
    var toggleBookmark: () -> Void
    var share: () -> Void
}

struct FixedPageReaderControlsOverlay: View {
    @ObservedObject var state: FixedPageReaderState
    let book: Book
    let isBookmarked: Bool
    let isReadingAloud: Bool
    let actions: FixedPageReaderChromeActions
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isRTL: Bool {
        state.configuration.progression == .rightToLeft
    }

    private var pageIndicatorText: String {
        "\(state.currentPage + 1)/\(max(state.totalPages, state.currentPage + 1))"
    }

    private var pageAccessibilityText: String {
        "第 \(state.currentPage + 1) / \(max(state.totalPages, state.currentPage + 1)) 页"
    }

    var body: some View {
        ZStack(alignment: .top) {
            if state.showBookActions {
                // 卡片外面点一下收起卡片，不穿透到页面。
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { state.showBookActions = false }
                    .accessibilityHidden(true)
            }
            VStack(spacing: 0) {
                topChrome
                if state.showBookActions {
                    bookActionsCard
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer(minLength: 0)
                bottomChrome
            }
        }
        .foregroundStyle(Color.primary)
        .environment(\.colorScheme, .dark)
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: state.showBookActions)
    }

    // MARK: 顶栏

    private var topChrome: some View {
        HStack(spacing: 10) {
            glassCircleButton("chevron.backward", label: "返回", action: actions.close)
            VStack(spacing: 2) {
                Text(book.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(state.chapterTitle.isEmpty ? book.name : state.chapterTitle)
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.62))
                    .lineLimit(1)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background { glass(Capsule()) }
            .accessibilityElement(children: .combine)
            coverButton
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .background { Color.white.opacity(0.001).ignoresSafeArea(edges: .top).onTapGesture {} }
    }

    private var coverButton: some View {
        Button {
            state.showBookActions.toggle()
        } label: {
            BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.displayCoverUrl, width: 40, height: 56)
                .frame(width: 38, height: 38, alignment: .center)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                .frame(width: 44, height: 44)
                .background { glass(Circle()) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多")
        .accessibilityHint("书籍操作：书签、分享原文件等")
    }

    // MARK: 书籍操作卡片

    private var formatName: String {
        state.isManga ? "漫画" : "PDF"
    }

    private var bookActionsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.displayCoverUrl, width: 52, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(book.name)
                        .font(.headline)
                        .lineLimit(1)
                    if !book.author.isEmpty {
                        Text(book.author)
                            .font(.caption)
                            .foregroundStyle(Color.primary.opacity(0.6))
                            .lineLimit(1)
                    }
                    infoTag("格式", formatName)
                    infoTag("进度", "第 \(state.currentPage + 1) / \(max(state.totalPages, 1)) 页")
                    if let intro = book.intro?.trimmingCharacters(in: .whitespacesAndNewlines), !intro.isEmpty {
                        Text(intro)
                            .font(.caption)
                            .foregroundStyle(Color.primary.opacity(0.6))
                            .lineLimit(3)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.05)))
            ReaderBookActionGrid(items: bookActionItems, columns: 4) { item in
                actionCell(item)
            }
        }
        .padding(14)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 560)
        .background { panelGlass(RoundedRectangle(cornerRadius: 24, style: .continuous)) }
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onTapGesture {}
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var bookActionItems: [ReaderBookActionItem] {
        var items: [ReaderBookActionItem] = []
        items.append(ReaderBookActionItem("list.bullet", "目录", enabled: !state.chapterListItems.isEmpty, action: {
            state.showBookActions = false
            state.onStopAutoScroll?()
            state.showChapterList = true
        }))
        items.append(ReaderBookActionItem("bookmark", "书签列表", action: {
            state.showBookActions = false
            actions.showBookmarks()
        }))
        items.append(ReaderBookActionItem(isBookmarked ? "bookmark.fill" : "bookmark.circle", isBookmarked ? "取消书签" : "添加书签",
                                          enabled: state.totalPages > 0, action: {
            actions.toggleBookmark()
        }))
        items.append(ReaderBookActionItem("square.and.arrow.up", "分享原文件", action: {
            state.showBookActions = false
            actions.share()
        }))
        return items
    }

    private func actionCell(_ item: ReaderBookActionItem) -> some View {
        Button(action: item.action) {
            VStack(spacing: 7) {
                Image(systemName: item.icon)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(item.enabled ? ReadingTheme.accent : Color.secondary.opacity(0.5))
                    .frame(height: 26)
                Text(item.title)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(item.enabled ? Color.primary : Color.secondary.opacity(0.5))
        .disabled(!item.enabled)
        .accessibilityLabel(item.title)
    }

    private func infoTag(_ label: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(ReadingTheme.accent.opacity(0.15)))
                .foregroundStyle(ReadingTheme.accent)
            Text(value)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
    }

    // MARK: 底栏

    private var bottomChrome: some View {
        VStack(spacing: 4) {
            progressControls
            HStack(spacing: 0) {
                barIcon("list.bullet", label: "目录", enabled: !state.chapterListItems.isEmpty) {
                    state.onStopAutoScroll?()
                    state.showChapterList = true
                }
                if state.hasTextLayer {
                    barIcon(isReadingAloud ? "waveform" : "speaker.wave.2", label: isReadingAloud ? "停止朗读" : "朗读",
                            isActive: isReadingAloud, action: actions.toggleSpeech)
                    barIcon("magnifyingglass", label: "搜索", action: actions.showSearch)
                }
                barIcon("slider.horizontal.3", label: "阅读设置") {
                    state.onStopAutoScroll?()
                    actions.showSettings()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 4)
        .frame(maxWidth: 560)
        .background { panelGlass(RoundedRectangle(cornerRadius: 26, style: .continuous)) }
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .onTapGesture {}
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .background { Color.white.opacity(0.001).ignoresSafeArea(edges: .bottom).onTapGesture {} }
    }

    private var progressControls: some View {
        VStack(spacing: 2) {
            HStack(spacing: 8) {
                Text(state.chapterTitle.isEmpty ? book.name : state.chapterTitle)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(pageIndicatorText)
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(Color.primary.opacity(0.62))
            .padding(.horizontal, 10)
            .accessibilityElement(children: .combine)
            HStack(spacing: 0) {
                chapterButton(forward: false)
                Slider(
                    value: Binding(
                        get: { Double(state.currentPage) },
                        set: { state.onJumpToPage?(Int($0.rounded())) }
                    ),
                    in: 0...Double(max(1, state.totalPages - 1)),
                    step: 1
                )
                .disabled(state.totalPages <= 1)
                // 值始终是正向的进度；从右到左的书把滑杆的轨道镜像过来（Aidoku 的做法），
                // 这样第一页时不会整条都是满的。
                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                .tint(Color.primary.opacity(0.8))
                .accessibilityLabel("阅读进度")
                .accessibilityValue(pageAccessibilityText)
                chapterButton(forward: true)
            }
            // 底栏本身不随界面语言镜像，只有上面的滑杆跟着书的方向。
            .environment(\.layoutDirection, .leftToRight)
        }
    }

    private func chapterButton(forward: Bool) -> some View {
        let nextChapter = forward != isRTL
        let enabled = !state.chapterListItems.isEmpty
        return Button {
            if nextChapter { state.onNextChapter?() } else { state.onPrevChapter?() }
        } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left")
                .font(.system(size: 19, weight: .regular))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.25)
        .accessibilityLabel(nextChapter ? "下一章" : "上一章")
    }

    private func barIcon(_ symbol: String, label: String, isActive: Bool = false, enabled: Bool = true,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 21, weight: .regular))
                .frame(maxWidth: .infinity, minHeight: 46)
                .background {
                    if isActive {
                        Capsule().fill(Color.primary.opacity(0.1)).padding(.horizontal, 14).padding(.vertical, 4)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    private func glassCircleButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .background { glass(Circle()) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: 玻璃

    /// 按钮、胶囊：和文字阅读页同一种玻璃（`AppGlassSurface`），底色是阅读器的黑。
    private func glass<S: InsettableShape>(_ shape: S) -> some View {
        AppGlassSurface(shape: shape, tint: .black, tintOpacity: 0.32, reduceTransparency: reduceTransparency)
            .environment(\.colorScheme, .dark)
    }

    /// 大块面板（底栏、书籍操作卡片）：和文字阅读页同一种面板底（`ReaderPanelSurface`）。
    private func panelGlass<S: InsettableShape>(_ shape: S) -> some View {
        ReaderPanelSurface(shape: shape, tint: .black, dark: true, reduceTransparency: reduceTransparency)
    }
}

// MARK: - Settings

struct FixedPageReaderSettingsView: View {
    @ObservedObject var state: FixedPageReaderState
    var onClose: () -> Void
    @AppStorage("fixedPage.doubleTapToZoom") private var doubleTapToZoom = true
    @AppStorage("fixedPage.mangaDefaultMode") private var mangaDefaultMode = FixedPageReadingMode.rtl.rawValue
    @AppStorage("fixedPage.pdfDefaultMode") private var pdfDefaultMode = FixedPageReadingMode.ltr.rawValue
    @AppStorage("fixedPage.autoScrollButton") private var autoScrollButton = false
    @AppStorage("fixedPage.autoScrollButtonPosition") private var autoScrollButtonPosition = FixedPageAutoScrollButtonPosition.right.rawValue
    @AppStorage("fixedPage.tapBothSidesNextPage") private var tapBothSidesNextPage = false
    @AppStorage("fixedPage.customTapZones") private var customTapZones = false
    @AppStorage("fixedPage.tapZoneActions") private var tapZoneActions = ""
    @AppStorage("readerAutoResume") private var autoResume = false
    // 墨卷：和文字阅读页「显示 › 屏幕设置」共用。
    @AppStorage("readerBrightness") private var brightness = 0.0
    @AppStorage("readerKeepScreenOn") private var keepScreenOn = false
    @AppStorage("screenOrientation") private var screenOrientation = "0"

    private var configuration: FixedPageReaderConfiguration { state.configuration }

    /// 0 表示跟随系统亮度；关掉「跟随系统」就从当前屏幕亮度开始调。
    private var followsSystemBrightness: Binding<Bool> {
        Binding(get: { brightness <= 0.05 }, set: { follows in
            brightness = follows ? 0 : max(Double(UIScreen.main.brightness), 0.06)
        })
    }

    private var brightnessBinding: Binding<Double> {
        Binding(get: { brightness > 0.05 ? brightness : Double(UIScreen.main.brightness) },
                set: { brightness = min(max($0, 0.06), 1) })
    }

    /// 和文字阅读页一样的屏幕方向选项（iPhone 不支持倒置竖屏）。
    private var orientationOptions: [(String, String)] {
        var options = [("0", "跟随系统"), ("1", "竖向"), ("2", "横向"), ("3", "跟随传感器")]
        if UIDevice.current.userInterfaceIdiom != .phone { options.append(("4", "反向竖屏")) }
        options.append(("5", "反向横屏"))
        return options
    }

    private var screenSection: some View {
        Section {
            Toggle("亮度跟随系统", isOn: followsSystemBrightness)
            if brightness > 0.05 {
                HStack(spacing: 10) {
                    Image(systemName: "sun.min").foregroundColor(.secondary)
                    Slider(value: brightnessBinding, in: 0.06...1)
                        .accessibilityLabel("亮度")
                        .accessibilityValue("\(Int((brightnessBinding.wrappedValue * 100).rounded()))%")
                    Image(systemName: "sun.max").foregroundColor(.secondary)
                }
            }
            Toggle("阅读时屏幕常亮", isOn: $keepScreenOn)
            Picker("屏幕方向", selection: $screenOrientation) {
                ForEach(orientationOptions, id: \.0) { option in
                    Text(option.1).tag(option.0)
                }
            }
        } header: {
            Text("屏幕")
        } footer: {
            Text("亮度、屏幕常亮和屏幕方向与文字阅读页共用。")
        }
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    Picker("阅读模式", selection: Binding(get: { configuration.mode }, set: { selectMode($0) })) {
                        ForEach(FixedPageReadingMode.allCases, id: \.rawValue) { mode in
                            Text(mode.localizedName).tag(mode)
                        }
                    }
                }
                defaultModeSection
                layoutSection
                screenSection
                Section {
                    Toggle("双击放大", isOn: $doubleTapToZoom)
                } footer: {
                    Text("关闭后，点一下会立即翻页或呼出菜单；双指缩放照常可用。所有书共用这个设置。")
                }
                if configuration.layout == .paged && !customTapZones {
                    Section {
                        Toggle("点两侧都翻下一页", isOn: $tapBothSidesNextPage)
                    } footer: {
                        Text("关闭时按阅读方向点一侧翻上一页、另一侧翻下一页；打开后点左右两侧都翻到下一页，点中间呼出菜单。")
                    }
                }
                tapZoneSection
                if configuration.layout == .continuousVerticalScroll {
                    autoScrollSection
                }
                Section {
                    Toggle("自动接续阅读", isOn: $autoResume)
                } footer: {
                    Text("离开 App 时如果正在阅读，下次打开会直接回到那本书。和文字阅读页共用这个设置。")
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("关闭")
                }
            }
        }
    }

    @ViewBuilder
    private var defaultModeSection: some View {
        if state.isManga {
            Section {
                Picker("漫画默认模式", selection: Binding(
                    get: { FixedPageReadingMode(rawValue: mangaDefaultMode) ?? .rtl },
                    set: { mode in
                        mangaDefaultMode = mode.rawValue
                        // 还在用旧的默认模式：这本书没单独选过。
                        if state.followsDefault { selectMode(mode, keepsFollowingDefault: true) }
                    }
                )) {
                    ForEach(FixedPageReadingMode.allCases, id: \.rawValue) { mode in
                        Text(mode.localizedName).tag(mode)
                    }
                }
            } footer: {
                Text("只套用到还没单独选过阅读模式的漫画。")
            }
        } else {
            Section {
                Picker("PDF 默认模式", selection: Binding(
                    get: { FixedPageReadingMode(rawValue: pdfDefaultMode) ?? .ltr },
                    set: { mode in
                        pdfDefaultMode = mode.rawValue
                        if state.followsDefault { selectMode(mode, keepsFollowingDefault: true) }
                    }
                )) {
                    ForEach(FixedPageReadingMode.allCases, id: \.rawValue) { mode in
                        Text(mode.localizedName).tag(mode)
                    }
                }
            } footer: {
                Text("只套用到还没单独选过阅读模式的 PDF。")
            }
        }
    }

    private var layoutSection: some View {
        Section {
            if configuration.layout == .paged {
                Picker("页面显示", selection: binding(\.pageSpreadLayout)) {
                    ForEach(FixedPageReaderConfiguration.PageSpreadLayout.allCases, id: \.rawValue) { layout in
                        Text(spreadTitle(layout)).tag(layout)
                    }
                }
                Toggle("封面单页偏移", isOn: binding(\.pageOffset))
                Toggle("自动切分双页大图", isOn: binding(\.splitWideImages))
            } else {
                Toggle("宽屏黑边限制", isOn: binding(\.pillarbox))
            }
            Toggle("自动裁切留白边框", isOn: binding(\.cropBorders))
            if #available(iOS 16.0, *) {
                Toggle("原文字选取与识别", isOn: binding(\.isLiveTextEnabled))
            }
        }
    }

    private var isRTL: Bool { configuration.progression == .rightToLeft }

    /// 自定义点击区域（Yuedu「翻页区块编辑」）：九宫格每格选一个动作，中间固定是菜单。所有漫画、PDF 共用。
    private var tapZoneSection: some View {
        Section {
            Toggle("自定义点击区域", isOn: Binding(get: { customTapZones }, set: { isOn in
                // 第一次打开时从现在的布局开始改。
                if isOn, tapZoneActions.isEmpty {
                    tapZoneActions = FixedPageTapZones.encode(FixedPageTapZones.defaultActions(isRTL: isRTL))
                }
                customTapZones = isOn
            }))
            if customTapZones {
                FixedPageTapZoneGrid(actions: Binding(
                    get: { FixedPageTapZones.actions(from: tapZoneActions, isRTL: isRTL) },
                    set: { tapZoneActions = FixedPageTapZones.encode($0) }
                ))
                Button("恢复默认布局") {
                    tapZoneActions = FixedPageTapZones.encode(FixedPageTapZones.defaultActions(isRTL: isRTL))
                }
            }
        } header: {
            Text("点击区域")
        } footer: {
            Text(customTapZones
                 ? "按屏幕上的位置设定，翻页模式和条漫模式通用（条漫里上一页 / 下一页是往上 / 往下滚一屏）。所有漫画和 PDF 共用。"
                 : "打开后可以给屏幕九个区域分别设定翻页、换章、书签、目录等动作。")
        }
    }

    private var autoScrollSection: some View {
        Section {
            Toggle("自动滚动", isOn: $autoScrollButton)
            if autoScrollButton {
                Picker("按钮位置", selection: $autoScrollButtonPosition) {
                    Text("左侧").tag(FixedPageAutoScrollButtonPosition.left.rawValue)
                    Text("右侧").tag(FixedPageAutoScrollButtonPosition.right.rawValue)
                }
                autoScrollSpeedRow
            }
        } footer: {
            Text("开启后，画面角落会出现播放按钮，点一下开始或暂停自动滚动。")
        }
    }

    private var autoScrollSpeedRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("速度")
                Spacer()
                Text("\(configuration.autoScrollSpeed)")
                    .font(.body.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            .accessibilityHidden(true)
            Slider(
                value: Binding(
                    get: { Double(configuration.autoScrollSpeed) },
                    set: { binding(\.autoScrollSpeed).wrappedValue = Int($0.rounded()) }
                ),
                in: Double(FixedPageReaderConfiguration.autoScrollSpeedRange.lowerBound)
                    ... Double(FixedPageReaderConfiguration.autoScrollSpeedRange.upperBound),
                step: 1
            )
            .accessibilityLabel("速度")
            .accessibilityValue("\(configuration.autoScrollSpeed)")
        }
    }

    /// 这本书换成 `mode`，保留它原来的各个开关。
    private func selectMode(_ mode: FixedPageReadingMode, keepsFollowingDefault: Bool = false) {
        var updated = FixedPageReaderConfiguration.recommendedDefault(for: mode)
        updated.cropBorders = configuration.cropBorders
        updated.isLiveTextEnabled = configuration.isLiveTextEnabled
        updated.pageSpreadLayout = configuration.pageSpreadLayout
        updated.pageOffset = configuration.pageOffset
        updated.splitWideImages = configuration.splitWideImages
        updated.pillarbox = configuration.pillarbox
        updated.autoScrollSpeed = configuration.autoScrollSpeed
        state.onSetConfiguration?(updated)
        if keepsFollowingDefault { state.followsDefault = true }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<FixedPageReaderConfiguration, Value>) -> Binding<Value> {
        Binding(get: { configuration[keyPath: keyPath] }, set: { value in
            var updated = configuration
            updated[keyPath: keyPath] = value
            state.onSetConfiguration?(updated)
        })
    }

    private func spreadTitle(_ layout: FixedPageReaderConfiguration.PageSpreadLayout) -> String {
        switch layout {
        case .single: return "单页"
        case .double: return "双页"
        case .auto: return "自动双页"
        }
    }
}

// MARK: - Table of contents

struct FixedPageChapterListView: View {
    @ObservedObject var state: FixedPageReaderState
    var onClose: () -> Void
    @State private var descending = false

    private var items: [FixedPageChapterListItem] {
        descending ? Array(state.chapterListItems.reversed()) : state.chapterListItems
    }

    var body: some View {
        ReadingNavigationStack {
            ScrollViewReader { proxy in
                List(items) { item in
                    Button {
                        state.onSelectChapter?(item.index)
                        onClose()
                    } label: {
                        HStack {
                            Text(item.title)
                                .foregroundColor(.primary)
                                .font(.subheadline)
                            Spacer()
                            if item.index == state.currentChapterIndex {
                                Image(systemName: "checkmark")
                                    .foregroundColor(ReadingTheme.accent)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .id(item.index)
                }
                .listStyle(.plain)
                .onAppear {
                    proxy.scrollTo(state.currentChapterIndex, anchor: .center)
                }
                .onChange(of: descending) { _ in
                    proxy.scrollTo(state.currentChapterIndex, anchor: .center)
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: onClose) { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(descending ? "正序" : "倒序") { descending.toggle() }
                }
            }
        }
    }
}

// MARK: - Auto-scroll button (webtoon layout)
//
// 开始、暂停自动滚动。只在设置里打开时显示，在设置的那一边的底角；页面滚动时变淡（和 Aidoku 一样）。

struct FixedPageAutoScrollButton: View {
    let isAutoScrolling: Bool
    let isContentScrolling: Bool
    let position: FixedPageAutoScrollButtonPosition
    let action: () -> Void

    var body: some View {
        VStack {
            Spacer()
            HStack {
                if position == .right { Spacer() }
                Button(action: action) {
                    Image(systemName: isAutoScrolling ? "pause.fill" : "play.fill")
                        .font(.body.weight(.bold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(FixedPageDimmedWhileScrollingButtonStyle(isDimmed: isContentScrolling))
                .accessibilityLabel(isAutoScrolling ? "暂停自动滚动" : "开始自动滚动")
                if position == .left { Spacer() }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
    }
}

/// 毛玻璃圆底；页面滚动时变淡，按下时恢复。
private struct FixedPageDimmedWhileScrollingButtonStyle: ButtonStyle {
    let isDimmed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Circle().fill(.regularMaterial))
            .environment(\.colorScheme, .dark)
            .opacity(isDimmed && !configuration.isPressed ? 0.35 : 1)
            .animation(.easeOut(duration: 0.2), value: isDimmed)
    }
}

/// 九宫格点击区域编辑（中间固定是菜单）。
private struct FixedPageTapZoneGrid: View {
    @Binding var actions: [Int]

    var body: some View {
        VStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { column in
                        cell(row * 3 + column)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func cell(_ index: Int) -> some View {
        VStack(spacing: 4) {
            Text(FixedPageTapZones.zoneNames[index])
                .font(.caption2)
                .foregroundColor(.secondary)
            if index == 4 {
                Text("菜单")
                    .font(.caption.weight(.medium))
                    .foregroundColor(ReadingTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 28)
            } else {
                Menu {
                    ForEach(FixedPageTapZones.choices, id: \.0) { choice in
                        Button {
                            var updated = actions
                            if updated.indices.contains(index) { updated[index] = choice.0 }
                            actions = updated
                        } label: {
                            if actions.indices.contains(index), actions[index] == choice.0 {
                                Label(choice.1, systemImage: "checkmark")
                            } else {
                                Text(choice.1)
                            }
                        }
                    }
                } label: {
                    Text(title(for: index))
                        .font(.caption.weight(.medium))
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 28)
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("\(FixedPageTapZones.zoneNames[index])：\(title(for: index))")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.12)))
    }

    private func title(for index: Int) -> String {
        guard actions.indices.contains(index) else { return "无动作" }
        let code = actions[index]
        return FixedPageTapZones.choices.first { $0.0 == code }?.1 ?? "无动作"
    }
}

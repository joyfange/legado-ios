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

    private var storedBook: Book {
        library.books.first { $0.bookUrl == book.bookUrl } ?? book
    }

    var body: some View {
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
            if state.showControls {
                FixedPageReaderControlsOverlay(state: state, onClose: close)
                    .transition(.opacity)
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
        .animation(.easeOut(duration: 0.2), value: state.showControls)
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
            UIApplication.shared.isIdleTimerDisabled = keepScreenOn
            state.onPageChanged = {
                guard UserDefaults.standard.object(forKey: "enableReadRecord") as? Bool ?? true else { return }
                let current = book
                Task { await activity.checkpoint(current) }
            }
        }
        .onDisappear {
            activity.cancelReading(book)
            UIApplication.shared.isIdleTimerDisabled = false
            state.onStopAutoScroll?()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { activity.beginReading(book) } else { activity.cancelReading(book) }
        }
        .onChange(of: state.isLoading) { loading in
            // 页面或出错页已经装好：开书动画可以收尾了。
            if !loading { ReaderOpenSignal.ready = true }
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

/// 从书架打开漫画、PDF：本地书文件不在记录的位置（应用更新后沙盒路径变了）时，先在书库目录里找回来再打开。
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
                FixedPageReaderView(book: resolved)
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

/// 阅读器菜单：顶部关闭、目录、标题、设置；底部上一章、进度滑杆（「第 n / m 页」）、下一章。
struct FixedPageReaderControlsOverlay: View {
    @ObservedObject var state: FixedPageReaderState
    var onClose: () -> Void
    @State private var showSettings = false

    private var isRTL: Bool {
        state.configuration.progression == .rightToLeft
    }

    private var pageIndicatorText: String {
        "第 \(state.currentPage + 1) / \(max(state.totalPages, state.currentPage + 1)) 页"
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Spacer(minLength: 0)
            bottomBar
        }
        .foregroundColor(.white)
        .environment(\.colorScheme, .dark)
        .sheet(isPresented: $showSettings) {
            FixedPageReaderSettingsView(state: state) { showSettings = false }
        }
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            barButton("xmark", label: "关闭", action: onClose)
            if !state.chapterListItems.isEmpty {
                barButton("list.bullet", label: "目录") {
                    state.onStopAutoScroll?()
                    state.showChapterList = true
                }
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
            Text(state.chapterTitle)
                .font(.headline)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
            Color.clear.frame(width: 44, height: 44)
            barButton("slider.horizontal.3", label: "阅读设置") {
                state.onStopAutoScroll?()
                showSettings = true
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 50)
        .background(barBackground.ignoresSafeArea(edges: .top))
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            chapterButton(forward: false)
            VStack(spacing: 2) {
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
                .tint(.white)
                .accessibilityLabel("阅读进度")
                .accessibilityValue(pageIndicatorText)
                Text(pageIndicatorText)
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.white.opacity(0.7))
                    .accessibilityHidden(true)
            }
            chapterButton(forward: true)
        }
        // 底栏本身不随界面语言镜像，只有上面的滑杆跟着书的方向。
        .environment(\.layoutDirection, .leftToRight)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(barBackground.ignoresSafeArea(edges: .bottom))
    }

    private var barBackground: some View {
        Rectangle().fill(.ultraThinMaterial)
            .overlay(Color.black.opacity(0.35))
    }

    private func barButton(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func chapterButton(forward: Bool) -> some View {
        let nextChapter = forward != isRTL
        return Button {
            if nextChapter { state.onNextChapter?() } else { state.onPrevChapter?() }
        } label: {
            Image(systemName: forward ? "forward.end" : "backward.end")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state.chapterListItems.isEmpty)
        .opacity(state.chapterListItems.isEmpty ? 0.35 : 1)
        .accessibilityLabel(nextChapter ? "下一章" : "上一章")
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

    private var configuration: FixedPageReaderConfiguration { state.configuration }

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
                Section {
                    Toggle("双击放大", isOn: $doubleTapToZoom)
                } footer: {
                    Text("关闭后，点一下会立即翻页或呼出菜单；双指缩放照常可用。所有书共用这个设置。")
                }
                if configuration.layout == .paged {
                    Section {
                        Toggle("点两侧都翻下一页", isOn: $tapBothSidesNextPage)
                    } footer: {
                        Text("关闭时按阅读方向点一侧翻上一页、另一侧翻下一页；打开后点左右两侧都翻到下一页，点中间呼出菜单。")
                    }
                }
                if configuration.layout == .continuousVerticalScroll {
                    autoScrollSection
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

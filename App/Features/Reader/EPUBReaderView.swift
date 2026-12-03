import SwiftUI
import UIKit
// Readium 3.8 predates Swift 6 Sendable annotations; ownership stays in this
// main-actor model and publication operations are awaited before presentation.
@preconcurrency import ReadiumShared
@preconcurrency import ReadiumStreamer
@preconcurrency import ReadiumNavigator

/// EPUB keeps its XHTML, CSS, SVG, images and navigation in Readium. The text
/// reader remains available for the app's existing speech and text tools.
@MainActor
final class EPUBReaderModel: ObservableObject, EPUBNavigatorDelegate {
    struct TOCEntry: Identifiable {
        let id: Int
        let link: ReadiumShared.Link
        let depth: Int
    }

    @Published private(set) var navigator: EPUBNavigatorViewController?
    @Published private(set) var location: Locator?
    @Published private(set) var tableOfContents: [TOCEntry] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoading = false
    /// 打开时不显示菜单（和文字阅读页一致），轻点中间才出现。
    @Published var showsControls = false
    var onLocationChanged: ((Locator, BookChapter) -> Void)?
    let book: Book
    let chapters: [BookChapter]
    let initialIndex: Int
    private let httpClient = DefaultHTTPClient()
    private var navigationAdapter: DirectionalNavigationAdapter?

    init(book: Book, chapters: [BookChapter], initialIndex: Int) {
        self.book = book
        self.chapters = chapters
        self.initialIndex = initialIndex
    }

    var currentChapter: BookChapter? {
        guard let location else { return chapters.first { $0.index == initialIndex } ?? chapters.first }
        let path = Self.path(location.href.string)
        let matches = chapters.filter { $0.resourceUrl == path }
        if let exact = matches.first(where: { chapter in
            chapter.startFragmentId.map { location.locations.fragments.contains($0) } == true
        }) { return exact }
        if let titled = matches.first(where: { $0.title == location.title }) { return titled }
        return matches.first ?? chapters.first { $0.index == initialIndex } ?? chapters.first
    }

    var progress: Double { location?.locations.totalProgression ?? 0 }

    func open(preferences: EPUBPreferences) async {
        guard navigator == nil, !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            guard let url = URL(string: book.bookUrl), url.isFileURL,
                  let file = FileURL(url: url) else { throw LocalBookError.missingFile }
            let retriever = AssetRetriever(httpClient: httpClient)
            let opener = PublicationOpener(parser: DefaultPublicationParser(
                httpClient: httpClient, assetRetriever: retriever, pdfFactory: DefaultPDFDocumentFactory()
            ))
            let asset = try await retriever.retrieve(url: file).get()
            let publication = try await opener.open(asset: asset, allowUserInteraction: false).get()
            try Task.checkCancellation()
            var initialLocation: Locator?
            if initialIndex == book.durChapterIndex, let saved = book.readConfig?.epubLocation {
                initialLocation = try? Locator(jsonString: saved)
            }
            if initialLocation == nil, initialIndex > 0,
               let chapter = chapters.first(where: { $0.index == initialIndex }), let link = link(for: chapter) {
                initialLocation = await publication.locate(link)
            }
            let controller = try EPUBNavigatorViewController(
                publication: publication, initialLocation: initialLocation,
                config: .init(preferences: preferences)
            )
            controller.delegate = self
            controller.view.accessibilityIdentifier = "reader.epub"
            // 轻点规则（参考 Apple 图书、微信读书）：菜单显示时任何地方轻点先收起菜单；
            // 菜单隐藏时左右各三成区域翻页，中间轻点打开菜单。以前每次轻点（包括翻页）都会切换菜单，
            // 菜单一出一收把正文区域挤高挤矮，书重新分页，看起来文字在跳。
            controller.addObserver(.tap { [weak self] _ in
                guard let self, self.showsControls else { return false }
                self.setControls(false)
                return true
            })
            let adapter = DirectionalNavigationAdapter(
                pointerPolicy: .init(edges: .horizontal, minimumHorizontalEdgeSize: 60, horizontalEdgeThresholdPercent: 0.3),
                animatedTransition: true,
                onNavigation: { [weak self] in self?.setControls(false) }
            )
            adapter.bind(to: controller)
            navigationAdapter = adapter
            controller.addObserver(.tap { [weak self] _ in
                self?.setControls(true)
                return true
            })
            var entries: [TOCEntry] = []
            func append(_ links: [ReadiumShared.Link], depth: Int) {
                for link in links {
                    entries.append(.init(id: entries.count, link: link, depth: depth))
                    append(link.children, depth: depth + 1)
                }
            }
            let toc = (try? await publication.tableOfContents().get()) ?? []
            append(toc.isEmpty ? publication.readingOrder : toc, depth: 0)
            tableOfContents = entries
            navigator = controller
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func apply(_ preferences: EPUBPreferences) { navigator?.submitPreferences(preferences) }

    func go(to link: ReadiumShared.Link) async {
        guard let navigator else { return }
        if !(await navigator.go(to: link)) { errorMessage = "无法跳转到这段内容" }
    }

    func go(to bookmark: Bookmark) async {
        if let json = bookmark.epubLocation, let locator = try? Locator(jsonString: json) {
            _ = await navigator?.go(to: locator)
        } else if let index = bookmark.resolvedChapterIndex(in: chapters), let link = link(for: chapters[index]) {
            await go(to: link)
        }
    }

    func go(toProgress progress: Double) async {
        guard let navigator, let locator = await navigator.publication.locate(progression: progress) else { return }
        _ = await navigator.go(to: locator)
    }

    func resumeAfterTextReading(_ updated: Book) async {
        guard updated.readConfig?.epubLocation == nil,
              let chapter = chapters.first(where: { $0.index == updated.durChapterIndex }), let link = link(for: chapter) else { return }
        await go(to: link)
    }

    func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
        location = locator
        if let chapter = currentChapter { onLocationChanged?(locator, chapter) }
    }

    func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
        errorMessage = error.localizedDescription
    }

    func setControls(_ visible: Bool) {
        guard showsControls != visible else { return }
        withAnimation(.easeOut(duration: 0.2)) { showsControls = visible }
    }

    func clearError() { errorMessage = nil }

    private func link(for chapter: BookChapter) -> ReadiumShared.Link? {
        guard let path = chapter.resourceUrl else { return nil }
        var parts = URLComponents()
        parts.path = path
        parts.fragment = chapter.startFragmentId
        guard let href = parts.string, let url = AnyURL(string: href) else { return nil }
        return ReadiumShared.Link(href: url.string, mediaType: .xhtml, title: chapter.title)
    }

    /// The table-of-contents entry for the current reading location: the
    /// last entry in the same resource whose fragment (if any) has been
    /// reached, otherwise the first entry for that resource.
    var currentTOCEntryID: Int? {
        guard let location else { return tableOfContents.first?.id }
        let path = Self.path(location.href.string)
        let sameResource = tableOfContents.filter { Self.path(String(describing: $0.link.href)) == path }
        if let fragmentMatch = sameResource.last(where: { entry in
            guard let fragment = URLComponents(string: String(describing: entry.link.href))?.fragment else { return false }
            return location.locations.fragments.contains(fragment)
        }) { return fragmentMatch.id }
        return sameResource.first?.id
    }

    static func path(_ href: String) -> String {
        (URLComponents(string: href)?.path ?? href).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

struct EPUBReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @StateObject private var model: EPUBReaderModel
    @State private var showsTOC = false
    @State private var showsSettings = false
    @State private var showsBookmarks = false
    @State private var showsTextReader = false
    @State private var sliderProgress = 0.0
    @State private var isScrubbing = false
    @State private var saveTask: Task<Void, Never>?
    @AppStorage("epubFontScale") private var fontScale = 1.0
    @AppStorage("epubScroll") private var scroll = false
    @AppStorage("epubPublisherStyles") private var publisherStyles = true
    @AppStorage("epubOriginalLayout") private var epubOriginalLayout = false
    @AppStorage("epubTheme2") private var theme = "reader"
    @AppStorage("epubLineHeight") private var lineHeight = 1.6
    @AppStorage("epubMargins") private var pageMargins = 1.0
    @AppStorage("epubJustify") private var justify = true
    @AppStorage("readerTheme") private var readerTheme = "wechat"
    @AppStorage("readerDarkTheme") private var readerDarkTheme = "night"
    @AppStorage("themeMode") private var themeMode = "0"

    init(book: Book, chapters: [BookChapter], initialIndex: Int) {
        _model = StateObject(wrappedValue: EPUBReaderModel(book: book, chapters: chapters, initialIndex: initialIndex))
    }

    /// 「跟随阅读主题」时用文字阅读页的配色，两种阅读方式看起来一样。
    private var readerStyle: ReaderStylePreset {
        if colorScheme == .dark {
            return ReaderStylePreset.resolve(ReaderStylePreset.isDarkID(readerDarkTheme) ? readerDarkTheme : "night")
        }
        return ReaderStylePreset.boundToAppTheme(themeMode: themeMode) ?? ReaderStylePreset.resolve(readerTheme)
    }

    private var pageBackground: UIColor {
        switch theme {
        case "light": .white
        case "sepia": UIColor(red: 0.98, green: 0.96, blue: 0.91, alpha: 1)
        case "dark": UIColor(white: 0.07, alpha: 1)
        case "system": colorScheme == .dark ? UIColor(white: 0.07, alpha: 1) : .white
        default: readerStyle.background
        }
    }

    private var isDarkPage: Bool {
        switch theme {
        case "dark": true
        case "light", "sepia": false
        case "system": colorScheme == .dark
        default: readerStyle.isDark
        }
    }

    private var preferences: EPUBPreferences {
        var value = EPUBPreferences(
            fontSize: fontScale,
            publisherStyles: publisherStyles,
            scroll: scroll,
            theme: theme == "sepia" ? .sepia : (isDarkPage ? .dark : .light)
        )
        if theme == "reader" {
            value.backgroundColor = ReadiumNavigator.Color(hex: readerStyle.background.readerHex)
            value.textColor = ReadiumNavigator.Color(hex: readerStyle.foreground.readerHex)
        }
        if !publisherStyles {
            // 不保留书里的 CSS 时才能改行距、页边距、对齐（Readium 的规则）。
            value.lineHeight = lineHeight
            value.pageMargins = pageMargins
            value.textAlign = justify ? .justify : .start
            value.hyphens = false
        }
        return value
    }

    var body: some View {
        ZStack {
            Color(uiColor: pageBackground).ignoresSafeArea()
            Group {
                if let navigator = model.navigator {
                    // 正文区域大小固定：菜单浮在上面，不再挤压正文，开关菜单时书不会重新分页。
                    EPUBNavigatorHost(navigator: navigator, background: pageBackground)
                } else if let error = model.errorMessage {
                    VStack(spacing: 16) {
                        Text("无法打开 EPUB").font(.headline)
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                        Button("重试") { Task { await model.open(preferences: preferences) } }
                        Button("返回书架") { dismiss() }
                    }.padding()
                } else {
                    ProgressView("正在打开 EPUB…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .top) {
            if model.showsControls || model.navigator == nil {
                topBar
                    .background(.regularMaterial, ignoresSafeAreaEdges: .top)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            if model.showsControls, model.navigator != nil {
                bottomBar
                    .background(.regularMaterial, ignoresSafeAreaEdges: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .preferredColorScheme(theme == "reader" || theme == "dark" || theme == "light" || theme == "sepia"
                              ? (isDarkPage ? .dark : .light) : nil)
        .statusBarHidden(!model.showsControls && model.navigator != nil)
        .navigationBarHidden(true)
        .readingTabBarHidden()
        .background(ReaderInteractivePopEnabler().frame(width: 0, height: 0))
        .task {
            model.onLocationChanged = { locator, chapter in
                guard !showsTextReader else { return }
                if !isScrubbing { sliderProgress = locator.locations.totalProgression ?? 0 }
                saveTask?.cancel()
                saveTask = Task {
                    do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
                    await library.updateProgress(for: model.book, chapter: chapter, epubLocation: locator.jsonString)
                }
            }
            activity.beginReading(model.book)
            await model.open(preferences: preferences)
        }
        .onChange(of: preferences) { model.apply($0) }
        .onChange(of: scenePhase) { phase in
            if phase != .active { saveProgress(); Task { await activity.endReading(model.book) } }
            else { activity.beginReading(model.book) }
        }
        .onDisappear {
            saveProgress()
            if !showsTextReader {
                model.onLocationChanged = nil
                Task { await activity.endReading(model.book) }
            }
        }
        .sheet(isPresented: $showsTOC) { tocSheet }
        .sheet(isPresented: $showsSettings) { settingsSheet.readingPresentationDetents([.medium, .large]) }
        .sheet(isPresented: $showsBookmarks) { bookmarksSheet }
        .fullScreenCover(isPresented: $showsTextReader, onDismiss: {
            if let book = library.books.first(where: { $0.bookUrl == model.book.bookUrl }) {
                Task { await model.resumeAfterTextReading(book) }
            }
            activity.beginReading(model.book)
        }) {
            ReadingNavigationStack {
                ReaderView(book: model.book, chapters: model.chapters,
                           initialIndex: model.currentChapter?.index ?? model.initialIndex, usesEPUBLayout: false)
            }
        }
        .alert("EPUB 阅读", isPresented: Binding(get: { model.navigator != nil && model.errorMessage != nil }, set: { if !$0 { model.clearError() } })) {
            Button("好") { model.clearError() }
        } message: { Text(model.errorMessage ?? "") }
    }

    private var topBar: some View {
        HStack(spacing: 16) {
            Button { saveProgress(); dismiss() } label: {
                Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold)).frame(width: 36, height: 36)
            }
            .accessibilityLabel("返回书架")
            VStack(alignment: .leading, spacing: 2) {
                Text(model.book.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(model.location?.title ?? model.currentChapter?.title ?? "EPUB")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Menu {
                Button("添加书签", systemImage: "bookmark") {
                    guard let locator = model.location, let chapter = model.currentChapter else { return }
                    Task {
                        await activity.addBookmark(book: model.book, chapter: chapter, position: 0,
                                                   content: locator.text.highlight ?? chapter.title, epubLocation: locator.jsonString)
                    }
                }
                Button("我的书签", systemImage: "bookmark.fill") { showsBookmarks = true }
                Button("文字阅读与朗读", systemImage: "speaker.wave.2") { saveProgress(); showsTextReader = true }
            } label: { Image(systemName: "ellipsis.circle").font(.title3).frame(width: 36, height: 36) }
            .accessibilityLabel("EPUB 更多")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            HStack {
                Slider(value: $sliderProgress, in: 0...1) { editing in
                    isScrubbing = editing
                    if !editing { Task { await model.go(toProgress: sliderProgress) } }
                }.accessibilityLabel("阅读进度")
                Text("\(Int(sliderProgress * 100))%")
                    .font(.caption.monospacedDigit()).frame(width: 42)
            }
            HStack {
                Button { Task { _ = await model.navigator?.goBackward(options: NavigatorGoOptions(animated: true)) } } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("上一页")
                Spacer()
                Button("目录", systemImage: "list.bullet") { showsTOC = true }
                Spacer()
                Button("排版", systemImage: "textformat.size") { showsSettings = true }
                Spacer()
                Button { Task { _ = await model.navigator?.goForward(options: NavigatorGoOptions(animated: true)) } } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("下一页")
            }.font(.subheadline)
        }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 6)
    }

    private var tocSheet: some View {
        ReadingNavigationStack {
            ScrollViewReader { proxy in
                let currentID = model.currentTOCEntryID
                List(model.tableOfContents) { entry in
                    Button {
                        showsTOC = false
                        Task { await model.go(to: entry.link) }
                    } label: {
                        HStack {
                            Text(entry.link.title ?? "未命名章节")
                                .foregroundStyle(entry.id == currentID ? ReadingTheme.accent : .primary)
                                .padding(.leading, CGFloat(min(entry.depth, 6)) * 14)
                            Spacer(minLength: 8)
                            if entry.id == currentID {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(ReadingTheme.accent)
                            }
                        }
                    }
                    .id(entry.id)
                    .listRowBackground(entry.id == currentID ? ReadingTheme.accent.opacity(0.08) : nil)
                    .accessibilityAddTraits(entry.id == currentID ? .isSelected : [])
                }
                .onAppear { ReaderTOCLocator.scroll(proxy, to: currentID) }
                .navigationTitle("目录").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("完成") { showsTOC = false } }
                    ToolbarItem(placement: .primaryAction) {
                        Button("定位当前章节", systemImage: "scope") {
                            ReaderTOCLocator.scroll(proxy, to: currentID, animated: true)
                        }
                        .accessibilityIdentifier("epub.toc.locate")
                    }
                }
            }
        }
    }

    private var settingsSheet: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    Picker("背景", selection: $theme) {
                        Text("跟随阅读主题").tag("reader")
                        Text("跟随系统").tag("system")
                        Text("白色").tag("light")
                        Text("纸色").tag("sepia")
                        Text("夜间").tag("dark")
                    }
                    Toggle("上下滚动阅读", isOn: $scroll)
                } footer: { Text("「跟随阅读主题」使用阅读设置里选的配色，和文字阅读一致。") }
                Section {
                    Toggle("使用原书排版", isOn: Binding(
                        get: { epubOriginalLayout },
                        set: { on in
                            showsSettings = false
                            saveProgress()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { epubOriginalLayout = on }
                        }
                    ))
                } footer: {
                    Text("关闭后回到和书源的书一样的阅读界面：同一套工具栏、字体、主题和翻页方式。")
                }
                Section("字号  \(Int(fontScale * 100))%") {
                    Slider(value: $fontScale, in: 0.7...2.2, step: 0.05)
                }
                Section {
                    Toggle("保留书里的 CSS 样式", isOn: $publisherStyles)
                    if !publisherStyles {
                        VStack(alignment: .leading) {
                            Text("行距  \(String(format: "%.1f", lineHeight))").font(.subheadline)
                            Slider(value: $lineHeight, in: 1.0...2.4, step: 0.1)
                        }
                        VStack(alignment: .leading) {
                            Text("页边距  \(String(format: "%.1f", pageMargins))").font(.subheadline)
                            Slider(value: $pageMargins, in: 0.5...2.5, step: 0.1)
                        }
                        Toggle("两端对齐", isOn: $justify)
                    }
                } footer: {
                    Text("关闭「保留书里的 CSS 样式」后可以调整行距、页边距和对齐。")
                }
            }
            .navigationTitle("EPUB 排版").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showsSettings = false } } }
        }
    }

    private var bookmarksSheet: some View {
        ReadingNavigationStack {
            List {
                if activity.bookmarks(for: model.book).isEmpty { Text("还没有书签").foregroundStyle(.secondary) }
                ForEach(activity.bookmarks(for: model.book)) { bookmark in
                    Button {
                        showsBookmarks = false
                        Task { await model.go(to: bookmark) }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(bookmark.chapterName)
                            Text(bookmark.bookText).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .swipeActions { Button("删除", role: .destructive) { Task { await activity.removeBookmark(bookmark) } } }
                }
            }
            .navigationTitle("书签").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showsBookmarks = false } } }
        }
    }

    private func saveProgress() {
        saveTask?.cancel()
        guard !showsTextReader, let locator = model.location, let chapter = model.currentChapter else { return }
        Task { await library.updateProgress(for: model.book, chapter: chapter, epubLocation: locator.jsonString) }
    }
}

private struct EPUBNavigatorHost: UIViewControllerRepresentable {
    let navigator: EPUBNavigatorViewController
    var background: UIColor = .systemBackground
    func makeUIViewController(context: Context) -> EPUBNavigatorViewController {
        navigator.view.backgroundColor = background
        return navigator
    }
    func updateUIViewController(_ controller: EPUBNavigatorViewController, context: Context) {
        if controller.view.backgroundColor != background { controller.view.backgroundColor = background }
    }
}

import SwiftUI
import UIKit
import WebKit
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
    var onLocationChanged: ((Locator, BookChapter) -> Void)?
    /// 菜单由阅读页（和书源的书同一套工具栏）管理：这里只问菜单开没开、请求开 / 关。
    var isMenuShown: () -> Bool = { false }
    var onMenu: ((Bool) -> Void)?
    /// 轻点书里的图片：解出来的图片文件，交给阅读页全屏查看。
    var onImage: ((URL) -> Void)?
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
            // 图片最大不超过一页（留出上下边距），宽不超过版心：长图、插图页不会被截成两半。
            let controller = try EPUBNavigatorViewController(
                publication: publication, initialLocation: initialLocation,
                config: .init(
                    preferences: preferences,
                    contentInset: [.compact: (top: 22, bottom: 26), .regular: (top: 44, bottom: 44)],
                    preloadPreviousPositionCount: 2,
                    preloadNextPositionCount: 4,
                    readiumCSSRSProperties: CSSRSProperties(
                        maxMediaWidth: CSSPercentLength(1.0),
                        maxMediaHeight: CSSVhLength(88),
                        boxSizingMedia: .borderBox
                    )
                )
            )
            controller.delegate = self
            controller.view.accessibilityIdentifier = "reader.epub"
            // 轻点规则和文字阅读页一致：菜单开着时任何地方轻点先收起；
            // 菜单关着时左右各三成翻页，中间轻点：点在图片上就全屏看图，否则打开菜单。
            controller.addObserver(.tap { [weak self] _ in
                guard let self, self.isMenuShown() else { return false }
                self.onMenu?(false)
                return true
            })
            let adapter = DirectionalNavigationAdapter(
                pointerPolicy: .init(edges: .horizontal, minimumHorizontalEdgeSize: 60, horizontalEdgeThresholdPercent: 0.3),
                animatedTransition: true
            )
            adapter.bind(to: controller)
            navigationAdapter = adapter
            controller.addObserver(.tap { [weak self] event in
                guard let self else { return false }
                let point = event.location
                Task { @MainActor in
                    if let file = await self.image(at: point) { self.onImage?(file) } else { self.onMenu?(true) }
                }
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

    /// 轻点位置上的图片（<img>、SVG 里的 <image>）；只有一张图的页面（封面、插图页）点哪里都算点图。
    /// 从书里读出图片写到缓存文件，返回文件地址。
    func image(at point: CGPoint) async -> URL? {
        guard let navigator else { return nil }
        var local = point
        if let hit = navigator.view.hitTest(point, with: nil) {
            var view: UIView? = hit
            while let current = view, !(current is WKWebView) { view = current.superview }
            if let web = view as? WKWebView { local = navigator.view.convert(point, to: web) }
        }
        let script = """
        (function(x, y) {
          function href(el) {
            var h = el.getAttribute('src') || el.getAttribute('href') || el.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
            return h ? new URL(h, document.baseURI).href : null;
          }
          var el = document.elementFromPoint(x, y);
          for (var i = 0; el && i < 5; i++) {
            var tag = (el.tagName || '').toLowerCase();
            if (tag === 'img') return el.currentSrc || el.src;
            if (tag === 'image') return href(el);
            if (tag === 'svg') { var inner = el.querySelector('image, img'); if (inner) return href(inner); }
            el = el.parentElement;
          }
          var all = document.querySelectorAll('img, svg image');
          var text = (document.body && document.body.innerText || '').replace(/\\s+/g, '');
          if (all.length === 1 && text.length < 60) return href(all[0]) || all[0].src;
          return null;
        })(\(Int(local.x)), \(Int(local.y)))
        """
        guard case .success(let value) = await navigator.evaluateJavaScript(script),
              let string = value as? String, let url = URL(string: string) else { return nil }
        // 资源地址的路径去掉前面几段（阅读引擎的本地服务前缀）后就是书里的路径。
        var components = url.path.split(separator: "/").map(String.init)
        while !components.isEmpty {
            let path = components.joined(separator: "/")
            if let href = AnyURL(string: path), let resource = navigator.publication.get(href),
               case .success(let data) = await resource.read(), !data.isEmpty {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("EPUBTap", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent(EPUBInlineContent.key(book.bookUrl + "/" + path) + ".img")
                guard (try? data.write(to: file, options: .atomic)) != nil else { return nil }
                return file
            }
            components.removeFirst()
        }
        return nil
    }

    func go(toChapter index: Int) async {
        guard let chapter = chapters.first(where: { $0.index == index }), let link = link(for: chapter) else { return }
        await go(to: link)
    }

    /// 本章（同一个 HTML 文件）里读到的位置，0～1。
    var chapterProgression: Double { location?.locations.progression ?? 0 }

    func go(toChapterProgression value: Double) async {
        guard let navigator, let location else { return }
        let target = location.copy(locations: {
            $0.progression = min(max(value, 0), 1)
            $0.totalProgression = nil
            $0.position = nil
            $0.fragments = []
        })
        _ = await navigator.go(to: target)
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

/// 「使用原书排版」时阅读页的正文区：书按自己的版式（CSS、字体、图片位置）显示，
/// 上下工具栏、目录、设置都是阅读页那一套，和书源的书完全一样。
struct EPUBOriginalPane: View {
    @StateObject private var reader: EPUBReaderModel
    let requestedIndex: Int
    let style: EPUBPaneStyle
    let background: UIColor
    let bridge: EPUBPaneBridge
    let isMenuShown: () -> Bool
    let onMenu: (Bool) -> Void
    let onChapter: (Int) -> Void
    let onImage: (URL) -> Void
    let onSave: (BookChapter, String) -> Void

    init(book: Book, chapters: [BookChapter], initialIndex: Int, requestedIndex: Int, style: EPUBPaneStyle,
         background: UIColor, bridge: EPUBPaneBridge, isMenuShown: @escaping () -> Bool, onMenu: @escaping (Bool) -> Void,
         onChapter: @escaping (Int) -> Void, onImage: @escaping (URL) -> Void, onSave: @escaping (BookChapter, String) -> Void) {
        _reader = StateObject(wrappedValue: EPUBReaderModel(book: book, chapters: chapters, initialIndex: initialIndex))
        self.requestedIndex = requestedIndex
        self.style = style
        self.background = background
        self.bridge = bridge
        self.isMenuShown = isMenuShown
        self.onMenu = onMenu
        self.onChapter = onChapter
        self.onImage = onImage
        self.onSave = onSave
    }

    private var preferences: EPUBPreferences { style.preferences }

    var body: some View {
        ZStack {
            Color(uiColor: background).ignoresSafeArea()
            if let navigator = reader.navigator {
                // 正文在安全区内（避开刘海和底部横条），菜单浮在上面，开关菜单不会重新分页。
                EPUBNavigatorHost(navigator: navigator, background: background)
            } else if let error = reader.errorMessage {
                VStack(spacing: 14) {
                    Text("无法按原书排版打开").font(.headline)
                    Text(error).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("重试") { Task { await reader.open(preferences: preferences) } }
                }
                .padding(32)
            } else {
                ProgressView()
            }
        }
        .task {
            bridge.reader = reader
            reader.isMenuShown = isMenuShown
            reader.onMenu = onMenu
            reader.onImage = onImage
            reader.onLocationChanged = { [bridge] locator, chapter in
                bridge.locatorJSON = locator.jsonString
                bridge.chapter = chapter
                // 翻页时不立刻写书架（每写一次整个书架都要刷新，翻页会卡）：换章时、停下 2 秒后再存。
                bridge.saveTask?.cancel()
                if chapter.index != bridge.lastChapterIndex {
                    bridge.lastChapterIndex = chapter.index
                    if let json = locator.jsonString { onSave(chapter, json) }
                    onChapter(chapter.index)
                } else {
                    bridge.saveTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard !Task.isCancelled, let json = locator.jsonString else { return }
                        onSave(chapter, json)
                    }
                }
            }
            bridge.lastChapterIndex = requestedIndex
            await reader.open(preferences: preferences)
        }
        .onChange(of: style) { reader.apply($0.preferences) }
        .onChange(of: requestedIndex) { index in
            // 目录、上一章 / 下一章：阅读页换了章节，这里跟着跳过去。
            guard index != reader.currentChapter?.index || reader.location == nil else { return }
            bridge.lastChapterIndex = index
            Task { await reader.go(toChapter: index) }
        }
        .onDisappear { bridge.flush(onSave) }
    }
}

/// 阅读页的设置（字号、主题、翻页方式）换算成原书排版引擎的设置。
struct EPUBPaneStyle: Equatable {
    var fontScale: Double
    var publisherStyles: Bool
    var scroll: Bool
    var isDark: Bool
    var background: String
    var foreground: String

    var preferences: EPUBPreferences {
        var value = EPUBPreferences(
            fontSize: fontScale,
            publisherStyles: publisherStyles,
            scroll: scroll,
            theme: isDark ? .dark : .light
        )
        value.backgroundColor = ReadiumNavigator.Color(hex: background)
        value.textColor = ReadiumNavigator.Color(hex: foreground)
        if !publisherStyles {
            value.lineHeight = 1.7
            value.textAlign = .justify
            value.hyphens = false
        }
        return value
    }
}

/// 原书排版正文区和阅读页之间的传话筒（不触发界面刷新）：当前位置、待保存的进度、引擎本身。
final class EPUBPaneBridge: @unchecked Sendable {
    weak var reader: EPUBReaderModel?
    var locatorJSON: String?
    var chapter: BookChapter?
    var lastChapterIndex = -1
    var saveTask: Task<Void, Never>?

    @MainActor var chapterProgression: Double { reader?.chapterProgression ?? 0 }

    @MainActor func flush(_ save: (BookChapter, String) -> Void) {
        saveTask?.cancel()
        if let chapter, let locatorJSON { save(chapter, locatorJSON) }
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

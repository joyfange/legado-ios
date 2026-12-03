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
final class EPUBReaderModel: NSObject, ObservableObject, EPUBNavigatorDelegate {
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
    /// 换翻页方式（上下滚动 ↔ 按页翻）重建引擎时接着读的位置。
    var startLocatorJSON: String?
    /// 翻页方式，和文字阅读页同一个设置：2 仿真、1 滑动、0 平移、4 无动画、3 上下滚动。
    var pageAnimation = 1 { didSet { if oldValue != pageAnimation { updateNativeScrolling() } } }
    /// 九宫格轻点动作（和文字阅读页同一套「点击区域设置」），以及非翻页动作交给阅读页处理。
    var clickActions: () -> [Int] = { [2, 0, 1, 2, 0, 1, 2, 1, 1] }
    var onAction: ((Int) -> Void)?
    /// 每次停在新的一页：本章第几页、共几页、本章读到的比例（页眉页脚、朗读起点用）。
    var onPage: ((Int, Int, Double) -> Void)?
    private var isTurning = false

    init(book: Book, chapters: [BookChapter], initialIndex: Int, startLocatorJSON: String? = nil) {
        self.book = book
        self.chapters = chapters
        self.initialIndex = initialIndex
        self.startLocatorJSON = startLocatorJSON
        super.init()
    }

    // MARK: - 翻页（仿真、滑动、平移、无动画都生效）

    private func handleTap(at point: CGPoint) async {
        guard let navigator else { return }
        let bounds = navigator.view.bounds
        let column = min(max(Int(point.x / max(bounds.width / 3, 1)), 0), 2)
        let row = min(max(Int(point.y / max(bounds.height / 3, 1)), 0), 2)
        let actions = clickActions()
        let index = row * 3 + column
        let action = index == 4 ? 0 : (actions.indices.contains(index) ? actions[index] : 0)
        switch action {
        // 翻页区直接翻，不先等「是不是点在图片上」的查询（以前要等这一步，连点几下才翻）。
        case 1: await turn(1)
        case 2: await turn(-1)
        case -1: break
        case 0:
            if let file = await image(at: point) { onImage?(file) } else { onMenu?(true) }
        default: onAction?(action)
        }
    }

    /// 动画进行中又点了翻页：记下来，动画一结束接着翻（以前直接丢掉，要点好几下）。
    private var queuedTurns = 0

    func turn(_ direction: Int) async {
        guard navigator != nil else { return }
        if isTurning {
            queuedTurns = max(min(queuedTurns + direction, 3), -3)
            return
        }
        isTurning = true
        await performTurn(direction)
        while queuedTurns != 0 {
            let next = queuedTurns > 0 ? 1 : -1
            queuedTurns -= next
            await performTurn(next)
        }
        isTurning = false
    }

    private func performTurn(_ direction: Int) async {
        guard let navigator else { return }
        func go(animated: Bool) async -> Bool {
            let options = NavigatorGoOptions(animated: animated)
            if direction > 0 { return await navigator.goForward(options: options) }
            return await navigator.goBackward(options: options)
        }
        switch pageAnimation {
        case 1, 3:
            _ = await go(animated: true)
        case 4:
            _ = await go(animated: false)
        default:
            // 仿真、平移：先拍下当前页，瞬间翻到下一页，再让拍下的旧页卷起 / 滑走。
            let container = navigator.view!
            guard let snapshot = container.snapshotView(afterScreenUpdates: false) else {
                _ = await go(animated: false)
                return
            }
            snapshot.frame = container.bounds
            container.addSubview(snapshot)
            guard await go(animated: false) else {
                snapshot.removeFromSuperview()
                return
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
            if pageAnimation == 2 {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    UIView.transition(with: container, duration: 0.42,
                                      options: [direction > 0 ? .transitionCurlUp : .transitionCurlDown, .curveEaseInOut],
                                      animations: { snapshot.removeFromSuperview() },
                                      completion: { _ in done.resume() })
                }
            } else {
                snapshot.layer.shadowColor = UIColor.black.cgColor
                snapshot.layer.shadowOpacity = 0.18
                snapshot.layer.shadowRadius = 8
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    UIView.animate(withDuration: 0.28, delay: 0, options: .curveEaseOut, animations: {
                        snapshot.transform = CGAffineTransform(translationX: (direction > 0 ? -1 : 1) * container.bounds.width, y: 0)
                    }, completion: { _ in
                        snapshot.removeFromSuperview()
                        done.resume()
                    })
                }
            }
        }
    }

    /// 只有「滑动」「上下滚动」用引擎自带的拖动；其他翻页方式关掉拖动，左右轻扫由这里按所选动画翻页。
    private func installSwipes(on controller: EPUBNavigatorViewController) {
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            swipe.cancelsTouchesInView = false
            controller.view.addGestureRecognizer(swipe)
        }
        updateNativeScrolling()
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        guard pageAnimation != 1, pageAnimation != 3, !isMenuShown() else { return }
        Task { await turn(gesture.direction == .left ? 1 : -1) }
    }

    private let disabledScrollViews = NSHashTable<UIScrollView>.weakObjects()

    func updateNativeScrolling() {
        guard let view = navigator?.view else { return }
        if pageAnimation == 1 || pageAnimation == 3 {
            for scroll in disabledScrollViews.allObjects { scroll.isScrollEnabled = true }
            disabledScrollViews.removeAllObjects()
            return
        }
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView, scroll.isPagingEnabled || scroll.superview is WKWebView, scroll.isScrollEnabled {
                scroll.isScrollEnabled = false
                disabledScrollViews.add(scroll)
            }
            view.subviews.forEach(walk)
        }
        walk(view)
    }

    /// 当前页在本章里是第几页（按版面算）。
    private func reportPage(_ locator: Locator) async {
        guard let navigator, let onPage else { return }
        let progression = locator.locations.progression ?? 0
        var total = 1
        if pageAnimation != 3,
           case .success(let value) = await navigator.evaluateJavaScript(
               "Math.max(1, Math.round(document.scrollingElement.scrollWidth / Math.max(window.innerWidth, 1)))"),
           let number = value as? NSNumber {
            total = max(number.intValue, 1)
        }
        let page = min(max(Int((progression * Double(total)).rounded(.down)) + 1, 1), total)
        onPage(page, total, progression)
    }

    // MARK: - 图片显示

    /// 书里的版式常把插图包在固定高度、裁掉溢出的盒子里，或者用 height="100%" 的 SVG 包着封面：
    /// 在分页排版里这些盒子高度算出来很小，图片就只剩一条。统一改成按页面大小完整显示。
    func navigator(_ navigator: EPUBNavigatorViewController, setupUserScripts userContentController: WKUserContentController) {
        // 不用 vh：分页排版里网页刚建好时高度还是 0，按 vh 算出来的最大高度极小，
        // 插图（例如每章开头 756×420 的题图）就被压成一条。改为按实际页面高度（像素）限制，页面尺寸变了再算一次。
        let script = """
        (function() {
          var style = document.createElement('style');
          style.id = 'legado-media-fix';
          (document.head || document.documentElement).appendChild(style);
          function pageHeight() {
            var h = window.innerHeight || document.documentElement.clientHeight || 0;
            if (h < 200) { h = (window.screen && window.screen.height) ? window.screen.height * 0.8 : 600; }
            return Math.floor(h * 0.94);
          }
          function fix() {
            var h = pageHeight();
            style.textContent =
              'img, svg, image, video { max-width: 100% !important; max-height: ' + h + 'px !important; box-sizing: border-box !important; }' +
              'img { height: auto !important; object-fit: contain !important; }' +
              'svg[height="100%"], svg[height="100vh"] { height: ' + h + 'px !important; width: 100% !important; }';
            var nodes = document.querySelectorAll('img, svg');
            for (var i = 0; i < nodes.length; i++) {
              var el = nodes[i].parentElement;
              for (var depth = 0; el && el !== document.body && depth < 6; depth++) {
                var cs = getComputedStyle(el);
                if (cs.overflow !== 'visible' || cs.overflowY !== 'visible') { el.style.setProperty('overflow', 'visible', 'important'); }
                if (cs.height !== 'auto' && el.clientHeight + 2 < nodes[i].getBoundingClientRect().height) {
                  el.style.setProperty('height', 'auto', 'important');
                  el.style.setProperty('max-height', 'none', 'important');
                }
                el = el.parentElement;
              }
            }
          }
          fix();
          document.addEventListener('DOMContentLoaded', fix);
          window.addEventListener('load', fix);
          window.addEventListener('resize', fix);
          setTimeout(fix, 300);
          setTimeout(fix, 1200);
        })();
        """
        userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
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
            if let startLocatorJSON {
                initialLocation = try? Locator(jsonString: startLocatorJSON)
            }
            if initialLocation == nil, initialIndex == book.durChapterIndex, let saved = book.readConfig?.epubLocation {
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
                    preloadNextPositionCount: 4
                )
            )
            controller.delegate = self
            controller.view.accessibilityIdentifier = "reader.epub"
            // 轻点规则和文字阅读页完全一样：菜单开着时任何地方轻点先收起；
            // 菜单关着时按「点击区域设置」的九宫格动作（翻页、菜单、目录、书签……），点在图片上就全屏看图。
            controller.addObserver(.tap { [weak self] event in
                guard let self else { return false }
                if self.isMenuShown() {
                    self.onMenu?(false)
                    return true
                }
                let point = event.location
                Task { @MainActor in await self.handleTap(at: point) }
                return true
            })
            navigator = controller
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
            installSwipes(on: controller)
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
        updateNativeScrolling()
        Task { await reportPage(locator) }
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
    var clickActions: () -> [Int] = { [2, 0, 1, 2, 0, 1, 2, 1, 1] }
    var onAction: (Int) -> Void = { _ in }
    var onPage: (Int, Int, Double) -> Void = { _, _, _ in }

    init(book: Book, chapters: [BookChapter], initialIndex: Int, requestedIndex: Int, style: EPUBPaneStyle,
         background: UIColor, bridge: EPUBPaneBridge, isMenuShown: @escaping () -> Bool, onMenu: @escaping (Bool) -> Void,
         onChapter: @escaping (Int) -> Void, onImage: @escaping (URL) -> Void, onSave: @escaping (BookChapter, String) -> Void,
         clickActions: @escaping () -> [Int], onAction: @escaping (Int) -> Void, onPage: @escaping (Int, Int, Double) -> Void) {
        let start = bridge.locatorJSON
        var opened = book
        if start == nil, bridge.ignoresSavedLocation { opened.readConfig?.epubLocation = nil }
        _reader = StateObject(wrappedValue: EPUBReaderModel(book: opened, chapters: chapters, initialIndex: initialIndex,
                                                            startLocatorJSON: start))
        self.clickActions = clickActions
        self.onAction = onAction
        self.onPage = onPage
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
            reader.clickActions = clickActions
            reader.onAction = onAction
            reader.onPage = onPage
            reader.pageAnimation = style.pageAnimation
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
        .onChange(of: style) { value in
            reader.pageAnimation = value.pageAnimation
            reader.apply(value.preferences)
        }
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
    var pageAnimation: Int
    /// 阅读设置里的间距（和文字页同一套）：行距、段距（pt）、字距、左右边距（pt）、字号（pt）。
    var lineSpacing: Double = 12
    var paragraphSpacing: Double = 2
    var letterSpacing: Double = 0
    var horizontalPadding: Double = 16
    var fontSize: Double = 18
    var scroll: Bool { pageAnimation == 3 }
    var isDark: Bool
    var background: String
    var foreground: String

    var preferences: EPUBPreferences {
        // 间距设置必须在「不用出版方样式」时引擎才会应用，所以这里总是关掉出版方样式，
        // 再用「保留书里的字体和样式」决定要不要覆盖对齐、断字（书里的字体、颜色、图片、标题样式始终保留）。
        let size = max(fontSize, 10)
        var value = EPUBPreferences(
            fontSize: fontScale,
            publisherStyles: false,
            scroll: scroll,
            theme: isDark ? .dark : .light
        )
        value.backgroundColor = ReadiumNavigator.Color(hex: background)
        value.textColor = ReadiumNavigator.Color(hex: foreground)
        value.lineHeight = min(max((size * 1.25 + lineSpacing) / size, 1.0), 2.6)
        value.paragraphSpacing = min(max(paragraphSpacing / 16, 0), 2)
        value.letterSpacing = min(max(letterSpacing, 0), 1)
        value.pageMargins = min(max(horizontalPadding / 16, 0.3), 4)
        if !publisherStyles {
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
    /// 从文字页切到原书排版时不用上次原书排版存下的位置，从当前章开始。
    var ignoresSavedLocation = false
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

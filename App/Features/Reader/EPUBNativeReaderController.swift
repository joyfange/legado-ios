import CoreText
import UIKit

/// 自研 EPUB 阅读器（第 3、4 层的界面部分）：
/// - 当前章同步排版后立即显示（不出加载圈），前后章在后台排版；
/// - 每页（页眉 + 正文 + 页脚）是一个视图，翻页时整页一起动；
/// - 翻页方式：0 覆盖、1 滑动（手指拖动跟手）、2 仿真（UIPageViewController 卷页）、3 上下滚动、4 无动画；
/// - 阅读位置 = spine 序号 + 字符偏移，换字号、行距、边距后仍回到同一个字。
@MainActor
final class EPUBNativeReaderController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate,
    UITableViewDataSource, UITableViewDelegate, UIGestureRecognizerDelegate {
    struct PageRef: Equatable {
        var spine: Int
        var page: Int
    }

    let book: Book
    let chapters: [BookChapter]
    private(set) var publication: EPUBPublication?
    private(set) var openError: String?
    private(set) var style: EPUBPaneStyle

    var isMenuShown: () -> Bool = { false }
    var onMenu: (Bool) -> Void = { _ in }
    var onImage: (URL) -> Void = { _ in }
    var onAction: (Int) -> Void = { _ in }
    var clickActions: () -> [Int] = { [2, 0, 1, 2, 0, 1, 2, 1, 1] }
    /// 停在新的一页：位置、所在章节（书的目录章节）、本章第几页（从 1 开始）、本章共几页、本章读到的比例。
    var onLocation: (EPUBReadingPosition, BookChapter?, Int, Int, Double) -> Void = { _, _, _, _, _ in }

    private var layouts: [Int: EPUBChapterLayout] = [:]
    private var layoutOrder: [Int] = []
    private var pendingBuilds: Set<Int> = []
    private var typesetting: EPUBTypesetting?
    private var geometry: EPUBPageGeometry?
    /// 阅读位置锚点：翻页时更新；换排版设置时不变，所以反复调字号不会越跑越偏。
    private var anchor: EPUBReadingPosition
    private var current = PageRef(spine: 0, page: 0)
    private var installedMode = -1

    // 按页翻
    private let pageContainer = UIView()
    private var currentPageView: EPUBPageView?
    private var pageController: UIPageViewController?
    private var isAnimating = false
    private var queuedTurn = 0
    private var interactive: (target: PageRef, direction: Int, incoming: EPUBPageView)?
    private lazy var panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    private lazy var tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))

    // 上下滚动
    private var tableView: UITableView?
    private var scrollChrome: EPUBPageView?
    private var scrollItems: [PageRef] = []
    private var isAdjustingScroll = false
    private let errorLabel = UILabel()

    init(book: Book, chapters: [BookChapter], initialIndex: Int, startPosition: EPUBReadingPosition?, style: EPUBPaneStyle) {
        self.book = book
        self.chapters = chapters
        self.style = style
        anchor = EPUBReadingPosition(spine: 0, offset: 0)
        super.init(nibName: nil, bundle: nil)
        open(initialIndex: initialIndex, startPosition: startPosition)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 打开

    private func open(initialIndex: Int, startPosition: EPUBReadingPosition?) {
        guard let url = URL(string: book.bookUrl), url.isFileURL else {
            openError = "找不到这本书的文件"
            return
        }
        do {
            let publication = try EPUBPublication(url: url)
            self.publication = publication
            if let startPosition, publication.spine.indices.contains(startPosition.spine) {
                anchor = startPosition
            } else if let chapter = chapters.first(where: { $0.index == initialIndex }) ?? chapters.first,
                      let target = target(for: chapter, in: publication) {
                anchor = target
            }
            current = PageRef(spine: anchor.spine, page: 0)
        } catch {
            openError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 目录章节对应的 spine 序号和偏移（锚点在排版后才知道，先记 0，排版时换算）。
    private func target(for chapter: BookChapter, in publication: EPUBPublication) -> EPUBReadingPosition? {
        guard let path = chapter.resourceUrl, let spine = publication.spineIndex(forPath: path) else { return nil }
        pendingFragment = chapter.startFragmentId
        return EPUBReadingPosition(spine: spine, offset: 0)
    }

    /// 跳到章节内锚点：排版后再按锚点换算偏移。
    private var pendingFragment: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = style.backgroundColor
        view.clipsToBounds = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        pageContainer.frame = view.bounds
        pageContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pageContainer)
        tapGesture.delegate = self
        view.addGestureRecognizer(tapGesture)
        panGesture.delegate = self
        view.addGestureRecognizer(panGesture)
        view.accessibilityIdentifier = "reader.epub"
        if let openError {
            errorLabel.text = "无法打开这本书\n\(openError)"
            errorLabel.numberOfLines = 0
            errorLabel.textAlignment = .center
            errorLabel.textColor = style.textColor
            errorLabel.font = .preferredFont(forTextStyle: .subheadline)
            errorLabel.frame = view.bounds.insetBy(dx: 32, dy: 80)
            errorLabel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(errorLabel)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard publication != nil, view.bounds.width > 40, view.bounds.height > 80 else { return }
        let newGeometry = makeGeometry()
        if newGeometry != geometry || installedMode != style.pageAnimation {
            geometry = newGeometry
            relayout(force: false)
        }
    }

    // MARK: - 设置

    func apply(_ newStyle: EPUBPaneStyle) {
        let old = style
        style = newStyle
        guard isViewLoaded, publication != nil else { return }
        view.backgroundColor = newStyle.backgroundColor
        if old.typesettingKey != newStyle.typesettingKey || old.chromeKey != newStyle.chromeKey || old.pageAnimation != newStyle.pageAnimation {
            geometry = makeGeometry()
            relayout(force: old.pageAnimation != newStyle.pageAnimation)
        } else if old.appearanceKey != newStyle.appearanceKey || old.backgroundImage !== newStyle.backgroundImage {
            refreshVisiblePages()
        }
    }

    private func makeGeometry() -> EPUBPageGeometry {
        let size = view.bounds.size
        let safe = view.safeAreaInsets
        let band: CGFloat = 24
        let top = max(safe.top, 8)
        let bottom = max(safe.bottom, 6)
        let headerHeight: CGFloat = style.showsHeader ? band : 0
        let footerHeight: CGFloat = style.showsFooter ? band : 0
        let left = CGFloat(max(style.paddingLeft, 8))
        let right = CGFloat(max(style.paddingRight, 8))
        let contentTop = top + headerHeight + CGFloat(max(style.paddingTop, 0)) + 6
        let contentBottom = size.height - bottom - footerHeight - CGFloat(max(style.paddingBottom, 0)) - 6
        let content = CGRect(x: left, y: contentTop, width: max(size.width - left - right, 60),
                             height: max(contentBottom - contentTop, 80))
        return EPUBPageGeometry(
            size: size,
            contentRect: content,
            headerRect: CGRect(x: left, y: top, width: size.width - left - right, height: band),
            footerRect: CGRect(x: left, y: size.height - bottom - band, width: size.width - left - right, height: band)
        )
    }

    private func makeTypesetting(_ geometry: EPUBPageGeometry) -> EPUBTypesetting {
        EPUBTypesetting(
            fontSize: style.fontSize, fontName: style.fontName, boldText: style.boldText,
            lineSpacing: style.lineSpacing, paragraphSpacing: style.paragraphSpacing, letterSpacing: style.letterSpacing,
            indentEm: style.indentEm, publisherStyles: style.publisherStyles, vertical: style.vertical,
            pageWidth: Double(geometry.contentRect.width), pageHeight: Double(geometry.contentRect.height)
        )
    }

    /// 排版设置或页面大小变了：清掉旧排版，同步排当前章，回到锚点所在的页。
    private func relayout(force: Bool) {
        guard let geometry else { return }
        let newTypesetting = makeTypesetting(geometry)
        if newTypesetting != typesetting {
            typesetting = newTypesetting
            layouts.removeAll()
            layoutOrder.removeAll()
        }
        guard let layout = layout(for: anchor.spine) ?? firstAvailableLayout() else { return }
        if let fragment = pendingFragment {
            pendingFragment = nil
            anchor.offset = layout.content.anchors[fragment] ?? 0
        }
        anchor.spine = layout.spineIndex
        current = PageRef(spine: layout.spineIndex, page: layout.pageIndex(forOffset: anchor.offset))
        if force || installedMode != style.pageAnimation || style.pageAnimation == 3 {
            installMode()
        } else {
            showCurrent()
        }
        report()
        prefetch(around: current.spine)
    }

    private func firstAvailableLayout() -> EPUBChapterLayout? {
        guard let publication else { return nil }
        for index in publication.spine.indices {
            if let layout = layout(for: index) {
                anchor = EPUBReadingPosition(spine: index, offset: 0)
                return layout
            }
        }
        return nil
    }

    // MARK: - 排版缓存

    nonisolated static func makeLayout(publication: EPUBPublication, spine: Int, typesetting: EPUBTypesetting) -> EPUBChapterLayout? {
        guard let content = try? EPUBContentBuilder.build(publication: publication, spineIndex: spine, typesetting: typesetting) else {
            return nil
        }
        return EPUBPaginator.layout(content: content, typesetting: typesetting)
    }

    private func layout(for spine: Int) -> EPUBChapterLayout? {
        guard let publication, let typesetting, publication.spine.indices.contains(spine) else { return nil }
        if let cached = layouts[spine], cached.typesetting == typesetting { return cached }
        guard let layout = Self.makeLayout(publication: publication, spine: spine, typesetting: typesetting) else { return nil }
        store(layout, spine: spine)
        return layout
    }

    private func store(_ layout: EPUBChapterLayout, spine: Int) {
        layouts[spine] = layout
        layoutOrder.removeAll { $0 == spine }
        layoutOrder.append(spine)
        // 只留最近排过的几章，长书不占太多内存。
        while layoutOrder.count > 8 {
            let evicted = layoutOrder.removeFirst()
            if abs(evicted - current.spine) > 1 { layouts[evicted] = nil } else { layoutOrder.append(evicted); break }
        }
    }

    /// 后台排前后两章，翻到章节交界时不用等。
    private func prefetch(around spine: Int) {
        guard let publication, let typesetting else { return }
        for index in [spine + 1, spine - 1, spine + 2] where publication.spine.indices.contains(index) {
            guard layouts[index]?.typesetting != typesetting, !pendingBuilds.contains(index) else { continue }
            pendingBuilds.insert(index)
            Task { [weak self] in
                let layout = await Task.detached(priority: .utility) {
                    EPUBNativeReaderController.makeLayout(publication: publication, spine: index, typesetting: typesetting)
                }.value
                guard let self else { return }
                self.pendingBuilds.remove(index)
                guard let layout, self.typesetting == typesetting, self.layouts[index]?.typesetting != typesetting else { return }
                self.store(layout, spine: index)
            }
        }
    }

    // MARK: - 页面

    private func neighbor(of ref: PageRef, direction: Int) -> PageRef? {
        guard let publication, let layout = layout(for: ref.spine) else { return nil }
        if direction > 0 {
            if ref.page + 1 < layout.pages.count { return PageRef(spine: ref.spine, page: ref.page + 1) }
            var spine = ref.spine + 1
            while spine < publication.spine.count {
                if let next = self.layout(for: spine), !next.pages.isEmpty { return PageRef(spine: spine, page: 0) }
                spine += 1
            }
            return nil
        }
        if ref.page > 0 { return PageRef(spine: ref.spine, page: ref.page - 1) }
        var spine = ref.spine - 1
        while spine >= 0 {
            if let previous = self.layout(for: spine), !previous.pages.isEmpty {
                return PageRef(spine: spine, page: previous.pages.count - 1)
            }
            spine -= 1
        }
        return nil
    }

    private var appearance: EPUBPageAppearance {
        EPUBPageAppearance(background: style.backgroundColor, text: style.textColor, backgroundImage: style.backgroundImage,
                           showsHeader: style.showsHeader, showsFooter: style.showsFooter)
    }

    private func chrome(for ref: PageRef) -> EPUBPageChrome {
        guard let publication, let layout = layouts[ref.spine] ?? layout(for: ref.spine) else {
            return EPUBPageChrome(title: book.name, pageText: "", percent: "")
        }
        let offset = layout.pages.indices.contains(ref.page) ? layout.pages[ref.page].range.location : 0
        let chapter = bookChapter(spine: ref.spine, offset: offset, layout: layout)
        let title = chapter?.title ?? (layout.content.title.isEmpty ? book.name : layout.content.title)
        let total = publication.progress(spineIndex: ref.spine, fraction: layout.fraction(ofPage: ref.page)
                                         + (ref.page == layout.pages.count - 1 ? 1 / Double(max(layout.pages.count, 1)) : 0))
        let percent = String(format: "%.1f%%", total * 100)
        return EPUBPageChrome(title: title, pageText: "\(ref.page + 1)/\(layout.pages.count)", percent: percent)
    }

    private func makePageView(_ ref: PageRef, part: EPUBPageView.Part = .full) -> EPUBPageView {
        let geometry = geometry ?? makeGeometry()
        let view = EPUBPageView(publication: publication, geometry: geometry, appearance: appearance, chrome: chrome(for: ref), part: part)
        view.layout = layout(for: ref.spine)
        view.pageIndex = ref.page
        applyHighlight(to: view, spine: ref.spine)
        view.frame = CGRect(origin: .zero, size: geometry.size)
        return view
    }

    private func refreshVisiblePages() {
        for page in [currentPageView, interactive?.incoming, scrollChrome].compactMap({ $0 }) {
            page.appearance = appearance
            if page.part != .chromeOnly { applyHighlight(to: page, spine: page.layout?.spineIndex ?? -1) }
            page.backgroundColor = page.part == .contentOnly ? .clear : style.backgroundColor
            page.setNeedsDisplay()
        }
        if let pageController {
            for host in (pageController.viewControllers ?? []).compactMap({ $0 as? EPUBPageHostController }) {
                host.pageView.appearance = appearance
                applyHighlight(to: host.pageView, spine: host.spine)
                host.pageView.backgroundColor = style.backgroundColor
                host.pageView.setNeedsDisplay()
            }
        }
        tableView?.visibleCells.forEach { cell in
            if let pageView = cell.contentView.subviews.first as? EPUBPageView {
                pageView.appearance = appearance
                applyHighlight(to: pageView, spine: pageView.layout?.spineIndex ?? -1)
            }
            cell.contentView.subviews.first?.setNeedsDisplay()
        }
    }

    // MARK: - 翻页方式

    private func installMode() {
        installedMode = style.pageAnimation
        interactive?.incoming.removeFromSuperview()
        interactive = nil
        isAnimating = false
        if let pageController {
            pageController.willMove(toParent: nil)
            pageController.view.removeFromSuperview()
            pageController.removeFromParent()
            self.pageController = nil
        }
        tableView?.removeFromSuperview()
        tableView = nil
        scrollChrome?.removeFromSuperview()
        scrollChrome = nil
        currentPageView?.removeFromSuperview()
        currentPageView = nil
        panGesture.isEnabled = style.pageAnimation != 2 && style.pageAnimation != 3

        switch style.pageAnimation {
        case 2:
            let controller = UIPageViewController(transitionStyle: .pageCurl, navigationOrientation: .horizontal,
                                                  options: [.spineLocation: NSNumber(value: UIPageViewController.SpineLocation.min.rawValue)])
            controller.isDoubleSided = false
            controller.dataSource = self
            controller.delegate = self
            addChild(controller)
            controller.view.frame = pageContainer.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            controller.view.backgroundColor = style.backgroundColor
            pageContainer.addSubview(controller.view)
            controller.didMove(toParent: self)
            // 卷页控制器自带的「点边缘翻页」关掉，轻点统一按点击区域设置处理。
            for gesture in controller.gestureRecognizers where gesture is UITapGestureRecognizer { gesture.isEnabled = false }
            pageController = controller
            showCurrent()
        case 3:
            installScrollMode()
        default:
            showCurrent()
        }
    }

    private func showCurrent() {
        switch style.pageAnimation {
        case 2:
            guard let pageController else { return }
            pageController.setViewControllers([hostController(current)], direction: .forward, animated: false)
        case 3:
            reloadScroll()
        default:
            let pageView = makePageView(current)
            pageContainer.addSubview(pageView)
            currentPageView?.removeFromSuperview()
            currentPageView = pageView
        }
    }

    private func hostController(_ ref: PageRef) -> EPUBPageHostController {
        EPUBPageHostController(spine: ref.spine, page: ref.page, pageView: makePageView(ref))
    }

    private func setCurrent(_ ref: PageRef) {
        let changedChapter = ref.spine != current.spine
        current = ref
        if let layout = layouts[ref.spine], layout.pages.indices.contains(ref.page) {
            anchor = EPUBReadingPosition(spine: ref.spine, offset: layout.pages[ref.page].range.location)
        }
        report()
        if changedChapter { prefetch(around: ref.spine) }
    }

    private func report() {
        guard let layout = layouts[current.spine] else { return }
        let chapter = bookChapter(spine: current.spine, offset: anchor.offset, layout: layout)
        onLocation(anchor, chapter, current.page + 1, layout.pages.count, layout.fraction(ofPage: current.page))
    }

    /// 某个位置属于书里目录的哪一章（同一个 XHTML 里分了几章时按锚点区分）。
    private func bookChapter(spine: Int, offset: Int, layout: EPUBChapterLayout) -> BookChapter? {
        guard let publication else { return nil }
        let path = publication.spine[spine].path
        let matches = chapters.filter { $0.resourceUrl == path }
        if !matches.isEmpty {
            var best = matches[0]
            for chapter in matches {
                let start = chapter.startFragmentId.flatMap { layout.content.anchors[$0] } ?? 0
                if start <= offset { best = chapter }
            }
            return best
        }
        // 不在目录里的文件（封面、版权页）：算前一个有目录章节的文件的最后一章。
        var index = spine - 1
        while index >= 0 {
            let earlier = publication.spine[index].path
            if let chapter = chapters.last(where: { $0.resourceUrl == earlier }) { return chapter }
            index -= 1
        }
        return chapters.first
    }

    // MARK: - 对外操作（阅读页的进度条、目录、自动翻页）

    var chapterProgression: Double {
        guard let layout = layouts[current.spine] else { return 0 }
        if current.page == layout.pages.count - 1 && layout.pages.count > 1 { return 1 }
        return layout.fraction(ofPage: current.page)
    }

    var currentBookChapter: BookChapter? {
        guard let layout = layouts[current.spine] else { return nil }
        return bookChapter(spine: current.spine, offset: anchor.offset, layout: layout)
    }

    var currentPosition: EPUBReadingPosition { anchor }

    func go(toChapterProgression fraction: Double) {
        guard let layout = layout(for: current.spine) else { return }
        jump(to: EPUBReadingPosition(spine: current.spine, offset: layout.offset(forFraction: fraction)))
    }

    func go(toChapter index: Int) {
        guard let publication, let chapter = chapters.first(where: { $0.index == index }),
              let path = chapter.resourceUrl, let spine = publication.spineIndex(forPath: path),
              let layout = layout(for: spine) else { return }
        let offset = chapter.startFragmentId.flatMap { layout.content.anchors[$0] } ?? 0
        jump(to: EPUBReadingPosition(spine: spine, offset: offset))
    }

    func jump(to position: EPUBReadingPosition) {
        guard let layout = layout(for: position.spine) else { return }
        anchor = position
        current = PageRef(spine: position.spine, page: layout.pageIndex(forOffset: position.offset))
        if let interactive {
            interactive.incoming.removeFromSuperview()
            self.interactive = nil
        }
        showCurrent()
        report()
        prefetch(around: position.spine)
    }

    func turn(_ direction: Int) {
        guard publication != nil else { return }
        if style.pageAnimation == 3 {
            scrollByScreen(direction)
            return
        }
        if isAnimating {
            queuedTurn = max(min(queuedTurn + direction, 2), -2)
            return
        }
        guard let target = neighbor(of: current, direction: direction) else { return }
        switch style.pageAnimation {
        case 2:
            guard let pageController else { return }
            isAnimating = true
            let host = hostController(target)
            let navigation: UIPageViewController.NavigationDirection = direction > 0 ? .forward : .reverse
            Task { @MainActor in
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    pageController.setViewControllers([host], direction: navigation, animated: true) { _ in done.resume() }
                }
                self.isAnimating = false
                self.setCurrent(target)
                self.runQueuedTurn()
            }
        case 4:
            // 无动画：直接换内容，不加任何过渡层，不会闪。
            currentPageView?.layout = layout(for: target.spine)
            currentPageView?.pageIndex = target.page
            currentPageView?.chrome = chrome(for: target)
            currentPageView?.setNeedsDisplay()
            setCurrent(target)
        default:
            beginSlide(target: target, direction: direction)
            finishSlide(commit: true, velocity: 0, duration: style.pageAnimation == 1 ? 0.3 : 0.28)
        }
    }

    private func runQueuedTurn() {
        guard queuedTurn != 0 else { return }
        let direction = queuedTurn > 0 ? 1 : -1
        queuedTurn -= direction
        turn(direction)
    }

    // MARK: - 覆盖 / 滑动（跟手拖动）

    private func beginSlide(target: PageRef, direction: Int) {
        guard let currentPageView else { return }
        let incoming = makePageView(target)
        let width = pageContainer.bounds.width
        if style.pageAnimation == 1 {
            incoming.frame.origin.x = direction > 0 ? width : -width
            pageContainer.addSubview(incoming)
        } else if direction > 0 {
            // 覆盖·下一页：当前页从上面移走，下一页在下面不动。
            pageContainer.insertSubview(incoming, belowSubview: currentPageView)
            applyShadow(currentPageView)
        } else {
            // 覆盖·上一页：上一页从左边盖过来。
            incoming.frame.origin.x = -width
            pageContainer.addSubview(incoming)
            applyShadow(incoming)
        }
        interactive = (target, direction, incoming)
    }

    private func updateSlide(translation: CGFloat) {
        guard let interactive, let currentPageView else { return }
        let width = pageContainer.bounds.width
        let t = interactive.direction > 0 ? min(translation, 0) : max(translation, 0)
        if style.pageAnimation == 1 {
            currentPageView.frame.origin.x = t
            interactive.incoming.frame.origin.x = t + (interactive.direction > 0 ? width : -width)
        } else if interactive.direction > 0 {
            currentPageView.frame.origin.x = t
        } else {
            interactive.incoming.frame.origin.x = -width + t
        }
    }

    private func finishSlide(commit: Bool, velocity: CGFloat, duration: TimeInterval = 0.25) {
        guard let interactive, let currentPageView else { return }
        isAnimating = true
        let width = pageContainer.bounds.width
        let direction = interactive.direction
        let incoming = interactive.incoming
        let mode = style.pageAnimation
        let animations: @MainActor @Sendable () -> Void = {
            if mode == 1 {
                currentPageView.frame.origin.x = commit ? (direction > 0 ? -width : width) : 0
                incoming.frame.origin.x = commit ? 0 : (direction > 0 ? width : -width)
            } else if direction > 0 {
                currentPageView.frame.origin.x = commit ? -width - 12 : 0
            } else {
                incoming.frame.origin.x = commit ? 0 : -width - 12
            }
        }
        let target = interactive.target
        Task { @MainActor in
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState],
                               animations: animations) { _ in done.resume() }
            }
            self.interactive = nil
            currentPageView.layer.shadowOpacity = 0
            incoming.layer.shadowOpacity = 0
            if commit {
                currentPageView.removeFromSuperview()
                incoming.frame.origin.x = 0
                self.currentPageView = incoming
                self.setCurrent(target)
            } else {
                incoming.removeFromSuperview()
                currentPageView.frame.origin.x = 0
            }
            self.isAnimating = false
            self.runQueuedTurn()
        }
    }

    private func applyShadow(_ view: UIView) {
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowOpacity = 0.28
        view.layer.shadowRadius = 9
        view.layer.shadowOffset = CGSize(width: 3, height: 0)
        view.layer.shadowPath = UIBezierPath(rect: view.bounds).cgPath
    }

    private var panIgnored = false

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: pageContainer).x
        let velocity = gesture.velocity(in: pageContainer).x
        switch gesture.state {
        case .began:
            panIgnored = false
            if isMenuShown() {
                onMenu(false)
                panIgnored = true
                return
            }
            guard !isAnimating, interactive == nil else { panIgnored = true; return }
            let direction = (translation != 0 ? translation : velocity) < 0 ? 1 : -1
            guard let target = neighbor(of: current, direction: direction) else { panIgnored = true; return }
            if style.pageAnimation == 4 { return }
            beginSlide(target: target, direction: direction)
        case .changed:
            guard !panIgnored, style.pageAnimation != 4 else { return }
            updateSlide(translation: translation)
        case .ended, .cancelled, .failed:
            guard !panIgnored else { return }
            if style.pageAnimation == 4 {
                if gesture.state == .ended, abs(translation) > 24 || abs(velocity) > 300 { turn(translation < 0 ? 1 : -1) }
                return
            }
            guard let interactive else { return }
            let width = max(pageContainer.bounds.width, 1)
            let progress = interactive.direction > 0 ? -translation / width : translation / width
            let flick = interactive.direction > 0 ? velocity < -350 : velocity > 350
            let reverseFlick = interactive.direction > 0 ? velocity > 350 : velocity < -350
            let commit = gesture.state == .ended && !reverseFlick && (progress > 0.2 || flick)
            let remaining = commit ? max(1 - progress, 0.15) : max(progress, 0.15)
            finishSlide(commit: commit, velocity: velocity, duration: 0.12 + 0.2 * Double(remaining))
        default:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture {
            let velocity = panGesture.velocity(in: view)
            return abs(velocity.x) > abs(velocity.y)
        }
        return true
    }

    // MARK: - 轻点

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if isMenuShown() {
            onMenu(false)
            return
        }
        let point = gesture.location(in: view)
        let bounds = view.bounds
        let column = min(max(Int(point.x / max(bounds.width / 3, 1)), 0), 2)
        let row = min(max(Int(point.y / max(bounds.height / 3, 1)), 0), 2)
        let actions = clickActions()
        let index = row * 3 + column
        let action = index == 4 ? 0 : (actions.indices.contains(index) ? actions[index] : 0)
        let hit = hitTest(at: point)
        if let link = hit.link {
            open(link)
            return
        }
        if let image = hit.image, action == 0 || image.fullPage == false && column == 1 {
            showImage(image)
            return
        }
        switch action {
        case 1: turn(1)
        case 2: turn(-1)
        case -1: break
        case 0: onMenu(true)
        default: onAction(action)
        }
    }

    private func hitTest(at point: CGPoint) -> EPUBPageView.Hit {
        if style.pageAnimation == 3, let tableView {
            let local = view.convert(point, to: tableView)
            guard let indexPath = tableView.indexPathForRow(at: local), let cell = tableView.cellForRow(at: indexPath),
                  let pageView = cell.contentView.subviews.first as? EPUBPageView else { return .init() }
            return pageView.hit(at: view.convert(point, to: pageView))
        }
        if style.pageAnimation == 2, let host = pageController?.viewControllers?.first as? EPUBPageHostController {
            return host.pageView.hit(at: view.convert(point, to: host.pageView))
        }
        guard let currentPageView else { return .init() }
        return currentPageView.hit(at: view.convert(point, to: currentPageView))
    }

    private func open(_ link: EPUBLinkTarget) {
        if let external = link.external, let url = URL(string: external), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            UIApplication.shared.open(url)
            return
        }
        guard let publication, let path = link.path else { return }
        if let fragment = link.fragment,
           let note = EPUBContentBuilder.footnoteText(publication: publication, path: path, fragment: fragment),
           link.isNoteRef || note.count < 400 {
            let alert = UIAlertController(title: "注释", message: note, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .cancel))
            if !link.isNoteRef {
                alert.addAction(UIAlertAction(title: "跳转到注释", style: .default) { _ in
                    Task { @MainActor in self.jump(path: path, fragment: fragment) }
                })
            }
            present(alert, animated: true)
            return
        }
        jump(path: path, fragment: link.fragment)
    }

    private func jump(path: String, fragment: String?) {
        guard let spine = publication?.spineIndex(forPath: path), let layout = layout(for: spine) else { return }
        jump(to: EPUBReadingPosition(spine: spine, offset: fragment.flatMap { layout.content.anchors[$0] } ?? 0))
    }

    private func showImage(_ run: EPUBImageRun) {
        guard let publication, let data = try? publication.data(at: run.path) else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("EPUBTap", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = EPUBInlineContent.key(book.bookUrl + "/" + run.path) + "." + ((run.path as NSString).pathExtension.isEmpty ? "img" : (run.path as NSString).pathExtension)
        let file = folder.appendingPathComponent(name)
        guard (try? data.write(to: file, options: .atomic)) != nil else { return }
        onImage(file)
    }

    // MARK: - 朗读（按本引擎的文字逐段读，读到哪翻到哪）

    /// 朗读中的段落（本 spine 的字符范围）：页面上画浅色底。
    private(set) var speechHighlight: (spine: Int, range: NSRange)?
    var speechHighlightColor: UIColor = UIColor.systemYellow.withAlphaComponent(0.28)

    private func applyHighlight(to view: EPUBPageView, spine: Int) {
        view.highlightColor = speechHighlightColor
        view.highlight = speechHighlight?.spine == spine ? speechHighlight?.range : nil
    }

    func setSpeechHighlight(spine: Int, range: NSRange?) {
        let new = range.map { (spine: spine, range: $0) }
        if new?.spine == speechHighlight?.spine, new?.range == speechHighlight?.range { return }
        speechHighlight = new
        refreshVisiblePages()
    }

    /// 从某个位置读到本 spine 结尾的段落：每段一行文字（不含换行）和它在本 spine 里的范围。
    /// 第一段从位置所在处开始（本页从段落中间开始时只读本页这部分）。
    func speechParagraphs(from position: EPUBReadingPosition) -> [(text: String, range: NSRange)] {
        guard let layout = layout(for: position.spine) else { return [] }
        let text = layout.content.text as NSString
        var result: [(text: String, range: NSRange)] = []
        var start = 0
        let begin = min(max(position.offset, 0), text.length)
        while start < text.length {
            var end = start
            while end < text.length, text.character(at: end) != 0x0A { end += 1 }
            if end > begin {
                let from = max(start, begin)
                let range = NSRange(location: from, length: end - from)
                let raw = text.substring(with: range)
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                    .replacingOccurrences(of: "\u{2028}", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append((text: raw, range: range)) }
            }
            start = end + 1
        }
        return result
    }

    /// 当前页第一个字的位置（朗读从这里开始）。
    var currentPageStart: EPUBReadingPosition {
        guard let layout = layouts[current.spine], layout.pages.indices.contains(current.page) else { return anchor }
        let page = layout.pages[current.page]
        // 页首若是上一段剩下的空白 / 换行，跳到第一个字。
        let text = layout.content.text as NSString
        var offset = page.range.location
        while offset < NSMaxRange(page.range), [0x0A, 0x20, 0x2028, 0x3000, 0xFFFC].contains(text.character(at: offset)) { offset += 1 }
        return EPUBReadingPosition(spine: current.spine, offset: offset < NSMaxRange(page.range) ? offset : page.range.location)
    }

    /// 下一个有文字可读的 spine（跳过封面、插图页）。
    func nextReadableSpine(after spine: Int, direction: Int = 1) -> Int? {
        guard let publication else { return nil }
        var index = spine + direction
        while publication.spine.indices.contains(index) {
            if !speechParagraphs(from: EPUBReadingPosition(spine: index, offset: 0)).isEmpty { return index }
            index += direction
        }
        return nil
    }

    /// 跟读：朗读位置不在当前页时翻过去（相邻页带翻页动画，远处直接跳）。
    func follow(spine: Int, offset: Int) {
        guard let layout = layout(for: spine) else { return }
        let target = PageRef(spine: spine, page: layout.pageIndex(forOffset: offset))
        guard target != current else { return }
        if style.pageAnimation == 3 {
            jump(to: EPUBReadingPosition(spine: spine, offset: layout.pages[target.page].range.location))
            return
        }
        if !isAnimating, interactive == nil, neighbor(of: current, direction: 1) == target {
            turn(1)
        } else if !isAnimating {
            jump(to: EPUBReadingPosition(spine: spine, offset: layout.pages[target.page].range.location))
        }
    }

    /// 正文搜索、书签：在本章（目录章节对应的文件）里找这段文字，找到就跳到那个字；找不到按比例跳。
    func go(toText snippet: String, fraction: Double) {
        let needle = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let publication, !needle.isEmpty else {
            go(toChapterProgression: fraction)
            return
        }
        var spines = [current.spine]
        if let chapter = currentBookChapter, let path = chapter.resourceUrl, let spine = publication.spineIndex(forPath: path), spine != current.spine {
            spines.insert(spine, at: 0)
        }
        for spine in spines {
            guard let layout = layout(for: spine) else { continue }
            let text = layout.content.text as NSString
            // 多处出现时取离比例位置最近的一处。
            var best: Int?
            var searchRange = NSRange(location: 0, length: text.length)
            let expected = Int(Double(text.length) * fraction)
            while true {
                let found = text.range(of: needle, options: [], range: searchRange)
                guard found.location != NSNotFound else { break }
                if best == nil || abs(found.location - expected) < abs(best! - expected) { best = found.location }
                let next = NSMaxRange(found)
                guard next < text.length else { break }
                searchRange = NSRange(location: next, length: text.length - next)
            }
            if let best {
                jump(to: EPUBReadingPosition(spine: spine, offset: best))
                return
            }
        }
        go(toChapterProgression: fraction)
    }

    // MARK: - 仿真（卷页）

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard !isMenuShown(), let host = viewController as? EPUBPageHostController,
              let target = neighbor(of: PageRef(spine: host.spine, page: host.page), direction: -1) else { return nil }
        return hostController(target)
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard !isMenuShown(), let host = viewController as? EPUBPageHostController,
              let target = neighbor(of: PageRef(spine: host.spine, page: host.page), direction: 1) else { return nil }
        return hostController(target)
    }

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let host = pageViewController.viewControllers?.first as? EPUBPageHostController else { return }
        setCurrent(PageRef(spine: host.spine, page: host.page))
    }

    // MARK: - 上下滚动

    private func installScrollMode() {
        guard let geometry else { return }
        let chromeView = makePageView(current, part: .chromeOnly)
        chromeView.frame = pageContainer.bounds
        chromeView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pageContainer.addSubview(chromeView)
        scrollChrome = chromeView
        let table = UITableView(frame: CGRect(x: 0, y: geometry.contentRect.minY, width: geometry.size.width,
                                              height: geometry.contentRect.height), style: .plain)
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.showsVerticalScrollIndicator = false
        table.estimatedRowHeight = 0
        table.estimatedSectionHeaderHeight = 0
        table.estimatedSectionFooterHeight = 0
        table.contentInsetAdjustmentBehavior = .never
        table.sectionHeaderTopPadding = 0
        table.dataSource = self
        table.delegate = self
        table.register(UITableViewCell.self, forCellReuseIdentifier: "page")
        table.scrollsToTop = false
        pageContainer.addSubview(table)
        tableView = table
        reloadScroll()
    }

    private func pages(of spine: Int) -> [PageRef] {
        guard let layout = layout(for: spine) else { return [] }
        return layout.pages.indices.map { PageRef(spine: spine, page: $0) }
    }

    private func reloadScroll() {
        guard let tableView else { return }
        var items = pages(of: current.spine)
        if let publication, current.spine + 1 < publication.spine.count { items += pages(of: current.spine + 1) }
        scrollItems = items
        isAdjustingScroll = true
        tableView.reloadData()
        tableView.layoutIfNeeded()
        if let row = scrollItems.firstIndex(of: current) {
            tableView.contentOffset = CGPoint(x: 0, y: offset(ofRow: row))
        }
        isAdjustingScroll = false
        updateScrollChrome()
    }

    private func height(of ref: PageRef) -> CGFloat {
        guard let layout = layouts[ref.spine] ?? layout(for: ref.spine), layout.pages.indices.contains(ref.page) else { return 1 }
        let isLast = ref.page == layout.pages.count - 1
        let page = layout.pages[ref.page]
        if page.fullPageImage != nil { return (geometry?.contentRect.height ?? 400) }
        return isLast ? page.usedHeight + 24 : (geometry?.contentRect.height ?? page.usedHeight)
    }

    private func offset(ofRow row: Int) -> CGFloat {
        scrollItems.prefix(row).reduce(0) { $0 + height(of: $1) }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { scrollItems.count }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        scrollItems.indices.contains(indexPath.row) ? height(of: scrollItems[indexPath.row]) : 1
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "page", for: indexPath)
        cell.backgroundColor = .clear
        cell.selectionStyle = .none
        cell.contentView.subviews.forEach { $0.removeFromSuperview() }
        guard scrollItems.indices.contains(indexPath.row) else { return cell }
        let ref = scrollItems[indexPath.row]
        let pageView = makePageView(ref, part: .contentOnly)
        let rowHeight = height(of: ref)
        if pageView.page?.fullPageImage != nil {
            // 整页图片在滚动模式里按正文区等比显示。
            pageView.part = .full
            pageView.appearance.showsHeader = false
            pageView.appearance.showsFooter = false
            pageView.isOpaque = false
            pageView.backgroundColor = .clear
            pageView.frame = CGRect(x: geometry?.contentRect.minX ?? 0, y: 0,
                                    width: geometry?.contentRect.width ?? tableView.bounds.width, height: rowHeight)
        } else {
            pageView.frame = CGRect(x: 0, y: 0, width: tableView.bounds.width, height: rowHeight)
        }
        cell.contentView.addSubview(pageView)
        return cell
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === tableView, !isAdjustingScroll, let tableView else { return }
        let y = scrollView.contentOffset.y
        // 当前页：屏幕顶部所在的那一行。
        var accumulated: CGFloat = 0
        var top = scrollItems.first
        for item in scrollItems {
            let h = height(of: item)
            if accumulated + h > y + 1 { top = item; break }
            accumulated += h
        }
        if let top, top != current {
            setCurrent(top)
            updateScrollChrome()
        }
        let viewport = tableView.bounds.height
        if y + viewport * 3 > tableView.contentSize.height, let last = scrollItems.last, let publication,
           last.spine + 1 < publication.spine.count {
            let added = pages(of: last.spine + 1)
            if !added.isEmpty {
                let start = scrollItems.count
                scrollItems += added
                isAdjustingScroll = true
                tableView.insertRows(at: (start..<scrollItems.count).map { IndexPath(row: $0, section: 0) }, with: .none)
                isAdjustingScroll = false
            }
        }
        if y < viewport * 2, let first = scrollItems.first, first.spine > 0, first.page == 0 {
            let added = pages(of: first.spine - 1)
            if !added.isEmpty {
                let addedHeight = added.reduce(0) { $0 + height(of: $1) }
                scrollItems.insert(contentsOf: added, at: 0)
                isAdjustingScroll = true
                UIView.performWithoutAnimation {
                    tableView.insertRows(at: (0..<added.count).map { IndexPath(row: $0, section: 0) }, with: .none)
                    tableView.contentOffset.y = y + addedHeight
                }
                isAdjustingScroll = false
            }
        }
    }

    private func scrollByScreen(_ direction: Int) {
        guard let tableView else { return }
        let step = tableView.bounds.height * 0.92 * CGFloat(direction)
        let maxY = max(tableView.contentSize.height - tableView.bounds.height, 0)
        let target = min(max(tableView.contentOffset.y + step, 0), maxY)
        tableView.setContentOffset(CGPoint(x: 0, y: target), animated: true)
    }

    private func updateScrollChrome() {
        guard let scrollChrome else { return }
        scrollChrome.layout = layouts[current.spine]
        scrollChrome.pageIndex = current.page
        scrollChrome.chrome = chrome(for: current)
        scrollChrome.chrome.pageText = ""
        scrollChrome.setNeedsDisplay()
    }
}

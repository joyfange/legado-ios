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
    /// 「上滑退出阅读」。
    var onSwipeUp: (() -> Void)?
    /// 正则高亮：给一个 spine 的文字算出高亮范围（阅读页提供，规则在阅读页那边）。
    var decorationProvider: ((String) -> [EPUBDecorationSpan])?
    /// 长按正文：按住的词和它所在的段落（阅读页弹出「替换文字」）。
    var onLongPressText: ((String, String) -> Void)?
    /// 阅读页顶部的轻提示（编辑正文有改动找不到原位置时）。
    var onNotice: ((String) -> Void)?
    /// 已经提示过「编辑找不到位置」的 spine（同一章只提示一次）。
    private var noticedEditSpines: Set<String> = []
    /// 停在新的一页：位置、所在章节（书的目录章节）、本章第几页（从 1 开始）、本章共几页、本章读到的比例。
    var onLocation: (EPUBReadingPosition, BookChapter?, Int, Int, Double) -> Void = { _, _, _, _, _ in }

    private var layouts: [Int: EPUBChapterLayout] = [:]
    private var layoutOrder: [Int] = []
    private var pendingBuilds: Set<Int> = []
    private var typesetting: EPUBTypesetting?
    private var geometry: EPUBPageGeometry?
    /// 阅读位置锚点：翻页时更新；换排版设置时不变，所以反复调字号不会越跑越偏。
    private var anchor: EPUBReadingPosition
    /// 锚点在书的原文里的偏移（替换净化 / 编辑正文之前）：换了规则重新排版后按它换算回显示文字的偏移。
    private var anchorBase: Int?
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
    private lazy var longPressGesture: UILongPressGestureRecognizer = {
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        gesture.minimumPressDuration = 0.45
        return gesture
    }()
    private lazy var swipeUpGesture: UISwipeGestureRecognizer = {
        let gesture = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeUp(_:)))
        gesture.direction = .up
        return gesture
    }()
    /// 打开这本书的时间（「阅读时长」组件）。
    private let openedAt = Date()
    /// 页眉页脚里的时间、电量每 30 秒刷新一次。
    private var clockTask: Task<Void, Never>?
    /// 各 spine 的正则高亮（按文字算，换排版不变；规则、主题明暗或文字变了清空）。
    private var decorationCache: [Int: [EPUBDecorationSpan]] = [:]
    /// TOC 里不是卷名的章节（页眉页脚「第 x 章 / 共 y 章」）。
    private lazy var readableChapters: [BookChapter] = chapters.filter { !$0.isVolume }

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
                anchor = EPUBReadingPosition(spine: startPosition.spine, offset: startPosition.offset)
                anchorBase = startPosition.base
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
        swipeUpGesture.delegate = self
        swipeUpGesture.isEnabled = style.swipeUpExit && style.pageAnimation != 3
        view.addGestureRecognizer(swipeUpGesture)
        longPressGesture.delegate = self
        view.addGestureRecognizer(longPressGesture)
        view.accessibilityIdentifier = "reader.epub"
        clockTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self else { return }
                self.refreshChromeOnly()
            }
        }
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
        swipeUpGesture.isEnabled = newStyle.swipeUpExit && newStyle.pageAnimation != 3
        if old.highlightKey != newStyle.highlightKey || old.textTransform != newStyle.textTransform {
            decorationCache.removeAll()
        }
        if old.typesettingKey != newStyle.typesettingKey || old.chromeKey != newStyle.chromeKey || old.pageAnimation != newStyle.pageAnimation {
            geometry = makeGeometry()
            relayout(force: old.pageAnimation != newStyle.pageAnimation)
        } else if old.appearanceKey != newStyle.appearanceKey || old.backgroundImage !== newStyle.backgroundImage || old.tips != newStyle.tips {
            refreshVisiblePages()
        }
    }

    /// 页面几何：页眉页脚按「页眉页脚边距」摆放（和文字阅读页一样，页眉在安全区下面、页脚在安全区上面），
    /// 页眉页脚一行的高度按页眉页脚字体算；正文区在页眉页脚之间再留出正文的上下边距。
    private func makeGeometry() -> EPUBPageGeometry {
        // 和文字阅读页逐项对齐（同样的设置，正文出现在同样的位置）：
        // - 页眉一行 = 页眉上边距 + 一行页眉字的高度 + 页眉下边距，从安全区顶部开始；页脚同理贴着安全区底部；
        // - 正文区在页眉页脚之间，再留出正文上 / 下边距（文字阅读页是 UITextView 的 textContainerInset）；
        // - 左右边距再加 4pt（文字阅读页 textContainer.lineFragmentPadding = 4）。
        let size = view.bounds.size
        let safe = view.safeAreaInsets
        let band = max(ceil(style.tips.font.lineHeight), 12)
        let top = safe.top
        let bottom = safe.bottom
        let header = style.headerPadding
        let footer = style.footerPadding
        let headerY = top + max(header.top, 0)
        let footerY = size.height - bottom - max(footer.bottom, 0) - band
        let headerBottom = style.showsHeader ? headerY + band + max(header.bottom, 0) : top
        let footerTop = style.showsFooter ? footerY - max(footer.top, 0) : size.height - bottom
        let left = CGFloat(max(style.paddingLeft, 0)) + Self.lineFragmentPadding
        let right = CGFloat(max(style.paddingRight, 0)) + Self.lineFragmentPadding
        let contentTop = headerBottom + CGFloat(max(style.paddingTop, 0))
        let contentBottom = footerTop - CGFloat(max(style.paddingBottom, 0))
        let content = CGRect(x: left, y: contentTop, width: max(size.width - left - right, 60),
                             height: max(contentBottom - contentTop, 80))
        return EPUBPageGeometry(
            size: size,
            contentRect: content,
            headerRect: CGRect(x: max(header.left, 0), y: headerY,
                               width: max(size.width - max(header.left, 0) - max(header.right, 0), 20), height: band),
            footerRect: CGRect(x: max(footer.left, 0), y: footerY,
                               width: max(size.width - max(footer.left, 0) - max(footer.right, 0), 20), height: band)
        )
    }

    /// 文字阅读页 UITextView 的 lineFragmentPadding（正文左右各缩进 4pt）。
    static let lineFragmentPadding: CGFloat = 4

    private func makeTypesetting(_ geometry: EPUBPageGeometry) -> EPUBTypesetting {
        EPUBTypesetting(
            fontSize: style.fontSize, fontName: style.fontName, boldText: style.boldText,
            lineSpacing: style.lineSpacing, paragraphSpacing: style.paragraphSpacing, letterSpacing: style.letterSpacing,
            indentEm: style.indentEm, publisherStyles: style.publisherStyles, vertical: style.vertical,
            pageWidth: Double(geometry.contentRect.width), pageHeight: Double(geometry.contentRect.height),
            textAlignment: style.textAlignment, lightText: style.lightText, textTransform: style.textTransform,
            headingStyle: style.headingStyle, attributeTransform: style.fontTransform
        )
    }

    /// 排版设置或页面大小变了：清掉旧排版，同步排当前章，回到锚点所在的页。
    private func relayout(force: Bool) {
        guard let geometry else { return }
        endSelection()
        let newTypesetting = makeTypesetting(geometry)
        if newTypesetting != typesetting {
            if newTypesetting.textTransform != typesetting?.textTransform {
                decorationCache.removeAll()
                // 文字变了（替换规则、编辑正文）：先记下锚点在原文里的位置，重新排版后换算回来，停在同一个字。
                if anchorBase == nil, let old = layouts[anchor.spine] { anchorBase = old.content.offsetMap.backward(anchor.offset) }
            }
            typesetting = newTypesetting
            layouts.removeAll()
            layoutOrder.removeAll()
        }
        guard let layout = layout(for: anchor.spine) ?? firstAvailableLayout() else { return }
        if let fragment = pendingFragment {
            pendingFragment = nil
            anchorBase = nil
            anchor.offset = layout.content.anchors[fragment] ?? 0
        }
        if let base = anchorBase {
            anchorBase = nil
            if layout.spineIndex == anchor.spine { anchor.offset = min(layout.content.offsetMap.forward(base), max(layout.content.length - 1, 0)) }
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
        if layout.content.unappliedEdits > 0 {
            let key = "\(layout.content.path)|\(layout.content.unappliedEdits)|\(layout.typesetting.textTransform?.key ?? "")"
            if !noticedEditSpines.contains(key) {
                noticedEditSpines.insert(key)
                let count = layout.content.unappliedEdits
                let notice = onNotice
                Task { @MainActor in notice?("本章有 \(count) 处编辑正文的修改找不到原来的位置（原文已变化），已跳过") }
            }
        }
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
                           showsHeader: style.showsHeader, showsFooter: style.showsFooter,
                           tips: style.tips, underlineMode: style.underlineMode, openedAt: openedAt)
    }

    private func chrome(for ref: PageRef) -> EPUBPageChrome {
        guard let publication, let layout = layouts[ref.spine] ?? layout(for: ref.spine) else {
            return EPUBPageChrome(title: book.name, pageText: "", percent: "", bookName: book.name)
        }
        let offset = layout.pages.indices.contains(ref.page) ? layout.pages[ref.page].range.location : 0
        let chapter = bookChapter(spine: ref.spine, offset: offset, layout: layout)
        var title = chapter?.title ?? (layout.content.title.isEmpty ? book.name : layout.content.title)
        if let transform = style.textTransform { title = transform.apply(title) }
        let total = publication.progress(spineIndex: ref.spine, fraction: layout.fraction(ofPage: ref.page)
                                         + (ref.page == layout.pages.count - 1 ? 1 / Double(max(layout.pages.count, 1)) : 0))
        let percent = String(format: "%.1f%%", total * 100)
        let pageCount = max(layout.pages.count, 1)
        let number = chapter.flatMap { current in readableChapters.firstIndex { $0.index == current.index } }.map { $0 + 1 } ?? 1
        // 本章第一页用「首页」那套组件：本 spine 的第一页，或者同一文件里的章节从这一页开始。
        let chapterStart = chapter?.startFragmentId.flatMap { layout.content.anchors[$0] } ?? 0
        let isFirst = ref.page == layout.pageIndex(forOffset: chapterStart)
        return EPUBPageChrome(title: title, pageText: "\(ref.page + 1)/\(layout.pages.count)", percent: percent,
                              bookName: book.name, page: ref.page + 1, totalPages: pageCount,
                              chapterNumber: number, chapterCount: max(readableChapters.count, 1),
                              chapterFraction: pageCount > 1 ? Double(ref.page) / Double(pageCount - 1) : 1,
                              totalFraction: min(max(total, 0), 1), isFirstPage: isFirst)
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

    /// 只刷新页眉页脚（时间、电量）：整页重画，内容不变。
    private func refreshChromeOnly() {
        guard isViewLoaded, view.window != nil else { return }
        currentPageView?.setNeedsDisplay()
        scrollChrome?.setNeedsDisplay()
        pageController?.viewControllers?.forEach { $0.view.setNeedsDisplay() }
    }

    private func refreshVisiblePages() {
        for page in [currentPageView, interactive?.incoming, scrollChrome].compactMap({ $0 }) {
            page.appearance = appearance
            if let ref = page.layout.map({ PageRef(spine: $0.spineIndex, page: page.pageIndex) }), page.part != .contentOnly {
                page.chrome = chrome(for: ref)
            }
            if page.part != .chromeOnly { applyHighlight(to: page, spine: page.layout?.spineIndex ?? -1) }
            page.backgroundColor = page.part == .contentOnly ? .clear : style.backgroundColor
            page.setNeedsDisplay()
        }
        if let pageController {
            for host in (pageController.viewControllers ?? []).compactMap({ $0 as? EPUBPageHostController }) {
                host.pageView.appearance = appearance
                host.pageView.chrome = chrome(for: PageRef(spine: host.spine, page: host.page))
                applyHighlight(to: host.pageView, spine: host.spine)
                host.pageView.backgroundColor = style.backgroundColor
                host.pageView.setNeedsDisplay()
            }
        }
        if style.pageAnimation == 3 { updateScrollChrome() }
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
        if ref != current { endSelection() }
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
        onLocation(stamped(anchor), chapter, current.page + 1, layout.pages.count, layout.fraction(ofPage: current.page))
        noteSpeechFollowPageChange()
    }

    /// 存进书架 / 书签的位置：带上原文偏移（换了替换规则后仍能回到同一个字）。
    func stamped(_ position: EPUBReadingPosition) -> EPUBReadingPosition {
        guard let layout = layouts[position.spine] else { return position }
        return EPUBReadingPosition(spine: position.spine, offset: position.offset, base: layout.content.offsetMap.backward(position.offset))
    }

    /// 读进来的位置：有原文偏移时按当前的替换规则换算成显示文字的偏移。
    func resolved(_ position: EPUBReadingPosition) -> EPUBReadingPosition {
        guard let base = position.base, let layout = layout(for: position.spine) else {
            return EPUBReadingPosition(spine: position.spine, offset: position.offset)
        }
        return EPUBReadingPosition(spine: position.spine, offset: min(layout.content.offsetMap.forward(base), max(layout.content.length - 1, 0)))
    }

    /// 某个位置属于书里目录的哪一章（同一个 XHTML 里分了几章时按锚点区分）。
    private func bookChapter(spine: Int, offset: Int, layout: EPUBChapterLayout) -> BookChapter? {
        bookChapter(spine: spine, offset: offset, anchors: layout.content.anchors)
    }

    private func bookChapter(spine: Int, offset: Int, anchors: [String: Int]) -> BookChapter? {
        guard let publication else { return nil }
        let path = publication.spine[spine].path
        let matches = chapters.filter { $0.resourceUrl == path }
        if !matches.isEmpty {
            var best = matches[0]
            for chapter in matches {
                let start = chapter.startFragmentId.flatMap { anchors[$0] } ?? 0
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

    func jump(to target: EPUBReadingPosition) {
        let position = resolved(target)
        guard let layout = layout(for: position.spine) else { return }
        anchorBase = nil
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
            if let currentPageView { applyHighlight(to: currentPageView, spine: target.spine) }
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
        // 选字期间：触摸交给选字层（点空白结束选字、拖选择柄），不翻页、不弹阅读菜单、不再长按。
        if selectionOverlay != nil { return false }
        if gestureRecognizer === longPressGesture { return onLongPressText != nil && !isMenuShown() }
        if gestureRecognizer === panGesture {
            let velocity = panGesture.velocity(in: view)
            return abs(velocity.x) > abs(velocity.y)
        }
        return true
    }

    @objc private func handleSwipeUp(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .ended, style.swipeUpExit, style.pageAnimation != 3, !isMenuShown() else { return }
        onSwipeUp?()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // 上滑退出和横向翻页手势互不干扰（横向拖动只在水平速度更大时开始）。
        gestureRecognizer === swipeUpGesture || otherGestureRecognizer === swipeUpGesture
    }

    // MARK: - 轻点

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if CACurrentMediaTime() - lastLongPress < 0.8 { return }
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

    // MARK: - 长按（替换文字）

    /// 刚长按过：松手时的轻点不再当作翻页 / 菜单。
    private var lastLongPress: CFTimeInterval = 0

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, !isMenuShown(), let onLongPressText else { return }
        lastLongPress = CACurrentMediaTime()
        let point = gesture.location(in: view)
        guard let pageView = visiblePageView(at: point),
              let index = pageView.characterIndex(at: view.convert(point, to: pageView)),
              let layout = pageView.layout else { return }
        let text = layout.content.text
        var picked = Self.pick(in: text, at: index)
        if picked == nil, layout.content.attributedString.attribute(EPUBAttribute.tableRow, at: index, effectiveRange: nil) != nil,
           let hit = pageView.tableCellIndex(at: view.convert(point, to: pageView)) {
            // 表格：单元格的文字画在网格里，按单元格自己的文字取词，段落就是这个单元格。
            picked = Self.pick(in: hit.row.cells[hit.cell].text.string, at: hit.index)
        }
        // 正文（横排）：和书源阅读页一样就地选字——选中按住的词，拖两头的选择柄改范围，菜单里拷贝 / 替换 / 查询 / 分享。
        // 表格单元格、竖排还是直接弹「替换文字」。
        if picked != nil, pageView.supportsSelection,
           layout.content.attributedString.attribute(EPUBAttribute.tableRow, at: index, effectiveRange: nil) == nil,
           let range = ReaderTextPick.wordRange(in: text, at: index) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            beginSelection(in: pageView, range: range)
            return
        }
        guard let pick = picked else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onLongPressText(pick.word, pick.paragraph)
    }

    // MARK: - 就地选字

    private var selectionOverlay: EPUBTextSelectionOverlay?

    private func beginSelection(in pageView: EPUBPageView, range: NSRange) {
        endSelection()
        guard let limit = pageView.selectableRange else { return }
        let clipped = NSIntersectionRange(range, limit)
        guard clipped.length > 0 else { return }
        let overlay = EPUBTextSelectionOverlay(frame: view.bounds, pageView: pageView, range: clipped, limit: limit)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.tintColor = view.tintColor
        overlay.onDismiss = { [weak self] in self?.endSelection() }
        overlay.onReplace = { [weak self] word, paragraph in
            self?.endSelection()
            self?.onLongPressText?(word, paragraph)
        }
        overlay.onLookup = { [weak self] word in
            guard let self else { return }
            self.present(UIReferenceLibraryViewController(term: word), animated: true)
        }
        overlay.onShare = { [weak self] word, rect in
            guard let self else { return }
            let activity = UIActivityViewController(activityItems: [word], applicationActivities: nil)
            activity.popoverPresentationController?.sourceView = self.view
            activity.popoverPresentationController?.sourceRect = rect
            self.present(activity, animated: true)
        }
        view.addSubview(overlay)
        selectionOverlay = overlay
        overlay.showMenu()
    }

    /// 结束选字（点空白处、翻页、重新排版、菜单里做完操作）。
    func endSelection() {
        guard let overlay = selectionOverlay else { return }
        selectionOverlay = nil
        overlay.hideMenu()
        overlay.removeFromSuperview()
    }

    /// 按住处的词（中文分词）和它所在的段落；按在空白、图片上返回 nil。
    static func pick(in text: String, at index: Int) -> (word: String, paragraph: String)? {
        let ns = text as NSString
        guard index >= 0, index < ns.length else { return nil }
        let unit = ns.character(at: index)
        if unit == 0xFFFC || unit == 0x0A || unit == 0x2028 { return nil }
        guard let wordRange = ReaderTextPick.wordRange(in: text, at: index) else { return nil }
        let paragraphRange = ns.paragraphRange(for: NSRange(location: index, length: 0))
        let clean: (String) -> String = { value in
            value.replacingOccurrences(of: "\u{FFFC}", with: "").replacingOccurrences(of: "\u{2028}", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let word = clean(ns.substring(with: wordRange))
        let paragraph = clean(ns.substring(with: paragraphRange))
        guard !word.isEmpty, !paragraph.isEmpty else { return nil }
        return (word, paragraph)
    }

    private func visiblePageView(at point: CGPoint) -> EPUBPageView? {
        if style.pageAnimation == 3, let tableView {
            let local = view.convert(point, to: tableView)
            guard let indexPath = tableView.indexPathForRow(at: local), let cell = tableView.cellForRow(at: indexPath) else { return nil }
            return cell.contentView.subviews.first as? EPUBPageView
        }
        if style.pageAnimation == 2 { return (pageController?.viewControllers?.first as? EPUBPageHostController)?.pageView }
        return currentPageView
    }

    // MARK: - 页眉页脚编辑、编辑正文

    /// 页眉、页脚两行在窗口里的位置（阅读页的页眉页脚拖动编辑层用，和文字阅读页同一套编辑器）。
    func tipBandFrames() -> [Int: CGRect] {
        guard isViewLoaded, let geometry = geometry ?? (view.bounds.width > 40 ? makeGeometry() : nil) else { return [:] }
        return [0: view.convert(geometry.headerRect, to: nil), 1: view.convert(geometry.footerRect, to: nil)]
    }

    /// 翻到本章第一页（有章节标题、用「首页」那套页眉页脚）或第二页（正文页）。
    func showChapterPage(first: Bool) {
        guard let layout = layouts[current.spine] else { return }
        let chapterStart = currentBookChapter?.startFragmentId.flatMap { layout.content.anchors[$0] } ?? 0
        let firstPage = layout.pageIndex(forOffset: chapterStart)
        let target = first ? firstPage : min(firstPage + 1, layout.pages.count - 1)
        guard target != current.page, layout.pages.indices.contains(target) else { return }
        jump(to: EPUBReadingPosition(spine: current.spine, offset: layout.pages[target].range.location))
    }

    /// 编辑正文：当前 spine 文件路径和显示的文字（已套用替换净化和以前的编辑）。
    var editableContent: (path: String, text: String)? {
        guard let publication, let layout = layouts[current.spine], publication.spine.indices.contains(current.spine) else { return nil }
        return (publication.spine[current.spine].path, layout.content.text)
    }

    /// 编辑正文保存时用：当前 spine 的内容（带替换净化之前的基准文字，改动按基准文字记位置）。
    var editableChapter: EPUBChapterContent? { layouts[current.spine]?.content }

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
            // 注释弹窗：半屏卡片，长注释可以滚动；按主题配色（参考 Yuedu-reader 的弹出注释）。
            var text = note
            if let transform = style.textTransform { text = transform.apply(text) }
            let popup = EPUBFootnoteController(text: text, background: style.backgroundColor, foreground: style.textColor,
                                               canJump: true) { [weak self] in
                self?.jump(path: path, fragment: fragment)
            }
            if let sheet = popup.sheetPresentationController {
                sheet.detents = text.count > 160 ? [.medium(), .large()] : [.medium()]
                sheet.prefersGrabberVisible = true
                sheet.preferredCornerRadius = 18
            }
            present(popup, animated: true)
            return
        }
        jump(path: path, fragment: link.fragment)
    }

    private func jump(path: String, fragment: String?) {
        guard let spine = publication?.spineIndex(forPath: path), let layout = layout(for: spine) else { return }
        jump(to: EPUBReadingPosition(spine: spine, offset: fragment.flatMap { layout.content.anchors[$0] } ?? 0))
    }

    private func showImage(_ run: EPUBImageRun) {
        guard let publication else { return }
        var data: Data?
        var ext = (run.path as NSString).pathExtension.isEmpty ? "img" : (run.path as NSString).pathExtension
        if run.svgSource != nil || ext.lowercased() == "svg" {
            // 矢量图：画成位图再全屏查看（图片查看器不能直接显示 SVG）。
            data = publication.image(for: run, maxPixel: 2_048).flatMap { UIImage(cgImage: $0).pngData() }
            ext = "png"
        } else {
            data = try? publication.data(at: run.path)
        }
        guard let data else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("EPUBTap", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = EPUBInlineContent.key(book.bookUrl + "/" + run.path) + "." + ext
        let file = folder.appendingPathComponent(name)
        guard (try? data.write(to: file, options: .atomic)) != nil else { return }
        onImage(file)
    }

    // MARK: - 朗读（按本引擎的文字逐段读，读到哪翻到哪）

    /// 朗读中的段落（本 spine 的字符范围）：这段文字改用高亮色画（和文字阅读页的跟读样式一致）。
    private(set) var speechHighlight: (spine: Int, range: NSRange)?
    var speechHighlightColor: UIColor = .systemRed {
        didSet { if speechHighlight != nil, !oldValue.isEqual(speechHighlightColor) { refreshVisiblePages() } }
    }

    private func applyHighlight(to view: EPUBPageView, spine: Int) {
        view.highlightColor = speechHighlightColor
        view.highlight = speechHighlight?.spine == spine ? speechHighlight?.range : nil
        view.decorations = decorations(for: spine)
    }

    /// 本 spine 的正则高亮（第一次画到这一章时按文字算一次）。
    private func decorations(for spine: Int) -> [EPUBDecorationSpan] {
        guard let decorationProvider, spine >= 0 else { return [] }
        if let cached = decorationCache[spine] { return cached }
        guard let layout = layouts[spine] else { return [] }
        let spans = decorationProvider(layout.content.text)
        if decorationCache.count > 12 { decorationCache.removeAll() }
        decorationCache[spine] = spans
        return spans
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
        return layout.content.speechParagraphs(from: position.offset)
    }

    /// 朗读离开阅读页后继续（后台朗读接管）：这个位置属于目录的哪一章、要存的位置（JSON）、本 spine 的标题。
    func speechProgress(spine: Int, offset: Int) -> (chapter: BookChapter?, json: String?, title: String) {
        guard let layout = layout(for: spine) else { return (nil, nil, book.name) }
        let chapter = bookChapter(spine: spine, offset: offset, layout: layout)
        let json = stamped(EPUBReadingPosition(spine: spine, offset: offset)).json
        let title = chapter?.title ?? (layout.content.title.isEmpty ? book.name : layout.content.title)
        return (chapter, json, title)
    }

    /// 当前页第一个字的位置（朗读从这里开始）。
    var currentPageStart: EPUBReadingPosition {
        guard let layout = layouts[current.spine], layout.pages.indices.contains(current.page) else { return anchor }
        let page = layout.pages[current.page]
        // 页首若是上一段剩下的空白 / 换行，跳到第一个字。
        let text = layout.content.text as NSString
        var offset = page.range.location
        while offset < NSMaxRange(page.range), [0x0A, 0x20, 0x2028, 0x3000, 0xFFFC].contains(text.character(at: offset)) { offset += 1 }
        return stamped(EPUBReadingPosition(spine: current.spine, offset: offset < NSMaxRange(page.range) ? offset : page.range.location))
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
    /// 用户自己翻到别的页（参考 Yuedu-reader）：暂停跟读，翻页不再被拉回朗读那一页，直到点「回到朗读位置」、
    /// 自己翻回朗读那一页，或朗读停止。
    func follow(spine: Int, offset: Int) {
        guard let layout = layout(for: spine) else { return }
        speechFollowPosition = EPUBReadingPosition(spine: spine, offset: offset)
        guard !speechFollowSuspended else { return }
        let target = PageRef(spine: spine, page: layout.pageIndex(forOffset: offset))
        guard !isSpeechPageVisible(target) else { return }
        if style.pageAnimation == 3 {
            followMoveTarget = target
            jump(to: EPUBReadingPosition(spine: spine, offset: layout.pages[target.page].range.location))
            return
        }
        if !isAnimating, interactive == nil, neighbor(of: current, direction: 1) == target {
            followMoveTarget = target
            turn(1)
        } else if !isAnimating {
            followMoveTarget = target
            jump(to: EPUBReadingPosition(spine: spine, offset: layout.pages[target.page].range.location))
        }
    }

    /// 用户翻离朗读所在页后暂停跟读（true）、回到朗读页后恢复（false）。阅读页据此显示「回到朗读位置」。
    var onSpeechFollowSuspended: ((Bool) -> Void)?
    private(set) var speechFollowSuspended = false
    /// 正在朗读的位置（跟读的目标）；nil 表示没有在朗读。
    private var speechFollowPosition: EPUBReadingPosition?
    /// 跟读自己发起的翻页 / 跳转的目标页：落到这一页不算用户翻页。
    private var followMoveTarget: PageRef?

    private func speechPage(for position: EPUBReadingPosition) -> PageRef? {
        guard let layout = layouts[position.spine] else { return nil }
        return PageRef(spine: position.spine, page: layout.pageIndex(forOffset: position.offset))
    }

    /// 朗读那一页是不是正显示着（滚动模式下屏幕上通常露出当前页和下一页）。
    private func isSpeechPageVisible(_ target: PageRef) -> Bool {
        if target == current { return true }
        if style.pageAnimation == 3, let next = neighbor(of: current, direction: 1), next == target { return true }
        return false
    }

    /// 页码变了（翻页、跳转、滚动）：不是跟读翻的就看是否离开了朗读那一页。
    private func noteSpeechFollowPageChange() {
        if let move = followMoveTarget {
            followMoveTarget = nil
            if move == current { return }
        }
        guard let position = speechFollowPosition, let target = speechPage(for: position) else { return }
        setSpeechFollowSuspended(!isSpeechPageVisible(target))
    }

    private func setSpeechFollowSuspended(_ suspended: Bool) {
        guard suspended != speechFollowSuspended else { return }
        speechFollowSuspended = suspended
        onSpeechFollowSuspended?(suspended)
    }

    /// 「回到朗读位置」：恢复跟读并翻到正在读的那一页。
    func resumeSpeechFollow() {
        setSpeechFollowSuspended(false)
        guard let position = speechFollowPosition, let target = speechPage(for: position), target != current,
              let layout = layouts[position.spine], layout.pages.indices.contains(target.page) else { return }
        followMoveTarget = target
        jump(to: EPUBReadingPosition(spine: position.spine, offset: layout.pages[target.page].range.location))
    }

    /// 这个位置在不在当前显示的这一页上。
    func isOnCurrentPage(spine: Int, offset: Int) -> Bool {
        guard spine == current.spine, let layout = layouts[spine] else { return false }
        return layout.pageIndex(forOffset: offset) == current.page
    }

    /// 朗读停止 / 换书：清掉跟读状态。
    func endSpeechFollow() {
        speechFollowPosition = nil
        followMoveTarget = nil
        setSpeechFollowSuspended(false)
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
            // 表格单元格里的文字（不在正文文字里）：跳到那一行。
            if let match = layout.content.matches(of: needle, limit: 1).first(where: \.inTable) {
                jump(to: EPUBReadingPosition(spine: spine, offset: match.offset))
                return
            }
        }
        go(toChapterProgression: fraction)
    }

    // MARK: - 全书搜索

    struct SearchHit: Identifiable, Sendable {
        let id: Int
        let position: EPUBReadingPosition
        let chapterTitle: String
        let snippet: String
        /// 关键字在 snippet 里的范围（UTF-16）。
        let match: NSRange
    }

    /// 在整本书（所有 spine）里找关键字：一个文件一个文件地在后台转成文字，换文件时检查是否已取消。
    /// 结果按书里的顺序，最多 `limit` 条。
    func searchBook(_ query: String, limit: Int = 300) async -> [SearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let publication, let typesetting, !needle.isEmpty else { return [] }
        var hits: [SearchHit] = []
        for spine in publication.spine.indices {
            if Task.isCancelled || hits.count >= limit { break }
            let content: EPUBChapterContent?
            if let cached = layouts[spine], cached.typesetting == typesetting {
                content = cached.content
            } else {
                content = await Task.detached(priority: .userInitiated) {
                    try? EPUBContentBuilder.build(publication: publication, spineIndex: spine, typesetting: typesetting)
                }.value
            }
            guard let content else { continue }
            // 正文文字和表格单元格里的文字都查（单元格文字画在网格里，不在正文文字里）。
            for match in content.matches(of: needle, limit: limit - hits.count) {
                let chapter = bookChapter(spine: spine, offset: match.offset, anchors: content.anchors)
                hits.append(SearchHit(id: hits.count, position: EPUBReadingPosition(spine: spine, offset: match.offset),
                                      chapterTitle: chapter?.title ?? content.title,
                                      snippet: match.snippet, match: match.match))
            }
        }
        return hits
    }

    /// 这个位置是否在当前显示的这一页上（书签按钮的状态）。
    func isOnCurrentPage(_ saved: EPUBReadingPosition) -> Bool {
        let position = resolved(saved)
        guard position.spine == current.spine, let layout = layouts[current.spine], layout.pages.indices.contains(current.page) else { return false }
        return NSLocationInRange(position.offset, layout.pages[current.page].range)
            || (current.page == layout.pages.count - 1 && position.offset >= layout.pages[current.page].range.location)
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
        // 上下滚动没有「页」：不显示页码组件，也不用「首页」那套布局（和文字阅读页一致）。
        scrollChrome.chrome.page = 0
        scrollChrome.chrome.isFirstPage = false
        scrollChrome.setNeedsDisplay()
    }
}

/// 注释弹窗：主题配色的半屏卡片，长注释可滚动；可以跳到注释在书里的位置。
final class EPUBFootnoteController: UIViewController {
    private let text: String
    private let background: UIColor
    private let foreground: UIColor
    private let canJump: Bool
    private let onJump: () -> Void

    init(text: String, background: UIColor, foreground: UIColor, canJump: Bool, onJump: @escaping () -> Void) {
        self.text = text
        self.background = background
        self.foreground = foreground
        self.canJump = canJump
        self.onJump = onJump
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = background
        let title = UILabel()
        title.text = "注释"
        title.font = .preferredFont(forTextStyle: .headline)
        title.textColor = foreground
        let close = UIButton(type: .system)
        close.setTitle("关闭", for: .normal)
        close.tintColor = foreground
        close.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        let jump = UIButton(type: .system)
        jump.setTitle("跳到注释位置", for: .normal)
        jump.tintColor = foreground.withAlphaComponent(0.75)
        jump.isHidden = !canJump
        jump.addTarget(self, action: #selector(jumpTapped), for: .touchUpInside)
        let header = UIStackView(arrangedSubviews: [title, UIView(), jump, close])
        header.axis = .horizontal
        header.spacing = 14
        header.alignment = .center
        let body = UITextView()
        body.isEditable = false
        body.backgroundColor = .clear
        body.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 24, right: 0)
        body.textContainer.lineFragmentPadding = 0
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 6
        body.attributedText = NSAttributedString(string: text, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: foreground, .paragraphStyle: paragraph
        ])
        let stack = UIStackView(arrangedSubviews: [header, body])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 22),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    @objc private func closeTapped() { dismiss(animated: true) }

    @objc private func jumpTapped() {
        onJump()
        dismiss(animated: true)
    }
}


// MARK: - EPUB 就地选字

/// EPUB 正文的选字层：盖在阅读页上，画选区底色（正好包住文字）和两头的选择柄，弹出编辑菜单。
/// 选字期间这一层接住所有触摸：点空白处结束选字，不会误翻页、弹出阅读菜单。
@MainActor
final class EPUBTextSelectionOverlay: UIView {
    private weak var pageView: EPUBPageView?
    private let text: NSString
    private let limit: NSRange
    private(set) var range: NSRange

    var onDismiss: (() -> Void)?
    var onReplace: ((String, String) -> Void)?
    var onLookup: ((String) -> Void)?
    var onShare: ((String, CGRect) -> Void)?

    private let highlight = CAShapeLayer()
    private let startHandle = Handle(isStart: true)
    private let endHandle = Handle(isStart: false)
    private var editMenu: AnyObject?
    /// 拖动选择柄时手指和这一行中线的距离（手指按在柄的圆点上，不是按在字上）。
    private var grabOffset: CGFloat = 0

    init(frame: CGRect, pageView: EPUBPageView, range: NSRange, limit: NSRange) {
        self.pageView = pageView
        self.text = (pageView.layout?.content.text ?? "") as NSString
        self.limit = limit
        self.range = range
        super.init(frame: frame)
        backgroundColor = .clear
        highlight.fillRule = .nonZero
        layer.addSublayer(highlight)
        for handle in [startHandle, endHandle] {
            addSubview(handle)
            handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragHandle(_:))))
        }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        if #available(iOS 16.0, *) {
            let driver = EPUBEditMenuDriver(owner: self)
            let interaction = UIEditMenuInteraction(delegate: driver)
            addInteraction(interaction)
            driver.interaction = interaction
            editMenu = driver
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        refresh()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        refresh()
    }

    // MARK: 画选区

    private var lineRects: [CGRect] {
        guard let pageView else { return [] }
        return pageView.selectionRects(for: range).map { pageView.convert($0, to: self) }
    }

    private func refresh() {
        let rects = lineRects
        let path = UIBezierPath()
        for rect in rects { path.append(UIBezierPath(rect: rect)) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        highlight.path = path.cgPath
        highlight.fillColor = tintColor.withAlphaComponent(0.26).cgColor
        CATransaction.commit()
        startHandle.color = tintColor
        endHandle.color = tintColor
        if let first = rects.first {
            startHandle.place(line: CGRect(x: first.minX, y: first.minY, width: 0, height: first.height))
        }
        if let last = rects.last {
            endHandle.place(line: CGRect(x: last.maxX, y: last.minY, width: 0, height: last.height))
        }
        startHandle.isHidden = rects.isEmpty
        endHandle.isHidden = rects.isEmpty
    }

    // MARK: 触摸

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // 选择柄的触摸区比画出来的大：先看柄，两个都碰到时取近的那个。
        let candidates = [startHandle, endHandle].filter { !$0.isHidden && $0.frame.contains(point) }
        if let nearest = candidates.min(by: { distance($0.anchor, point) < distance($1.anchor, point) }) { return nearest }
        return super.hitTest(point, with: event)
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        onDismiss?()
    }

    @objc private func dragHandle(_ gesture: UIPanGestureRecognizer) {
        guard let handle = gesture.view as? Handle, let pageView else { return }
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            hideMenu()
            grabOffset = handle.lineMidY - point.y
        case .changed:
            let target = pageView.convert(CGPoint(x: point.x, y: point.y + grabOffset), from: self)
            guard let caret = pageView.caretIndex(near: target) else { return }
            let lower = limit.location
            let upper = NSMaxRange(limit)
            var start = range.location
            var end = NSMaxRange(range)
            if handle.isStart {
                start = min(max(caret, lower), end - 1)
            } else {
                end = max(min(caret, upper), start + 1)
            }
            // 不把一个字（代理对、组合字符）劈开。
            start = text.rangeOfComposedCharacterSequence(at: min(start, max(text.length - 1, 0))).location
            if end < text.length { end = max(text.rangeOfComposedCharacterSequence(at: end).location, start + 1) }
            let updated = NSRange(location: start, length: max(end - start, 1))
            if updated != range {
                range = updated
                refresh()
                UISelectionFeedbackGenerator().selectionChanged()
            }
        case .ended, .cancelled:
            showMenu()
        default:
            break
        }
    }

    // MARK: 菜单

    private var selectedText: String {
        guard NSMaxRange(range) <= text.length else { return "" }
        return Self.clean(text.substring(with: range))
    }

    private var paragraph: String {
        guard range.location < text.length else { return selectedText }
        let value = Self.clean(text.substring(with: text.paragraphRange(for: NSRange(location: range.location, length: 0))))
        return value.isEmpty ? selectedText : value
    }

    private static func clean(_ value: String) -> String {
        value.replacingOccurrences(of: "\u{FFFC}", with: "").replacingOccurrences(of: "\u{2028}", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 菜单指向的位置：选区第一行的上沿中间。
    private var menuAnchor: CGRect {
        let rects = lineRects
        guard let first = rects.first else { return CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1) }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }

    func showMenu() {
        let anchor = menuAnchor
        if #available(iOS 16.0, *), let driver = editMenu as? EPUBEditMenuDriver, let interaction = driver.interaction {
            interaction.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: anchor.midX, y: anchor.minY)))
        } else {
            _ = becomeFirstResponder()
            let menu = UIMenuController.shared
            menu.menuItems = [
                UIMenuItem(title: "拷贝", action: #selector(epubCopy(_:))),
                UIMenuItem(title: "替换", action: #selector(epubReplace(_:))),
                UIMenuItem(title: "查询", action: #selector(epubLookup(_:))),
                UIMenuItem(title: "分享", action: #selector(epubShare(_:))),
            ]
            menu.showMenu(from: self, rect: anchor)
        }
    }

    func hideMenu() {
        if #available(iOS 16.0, *), let driver = editMenu as? EPUBEditMenuDriver {
            driver.interaction?.dismissMenu()
        } else {
            UIMenuController.shared.hideMenu(from: self)
        }
    }

    /// 菜单里的几项（iOS 16 起的编辑菜单用）。
    func menuActions() -> [UIMenuElement] {
        [
            UIAction(title: "拷贝", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.epubCopy(nil) },
            UIAction(title: "替换", image: UIImage(systemName: "arrow.left.arrow.right")) { [weak self] _ in self?.epubReplace(nil) },
            UIAction(title: "查询", image: UIImage(systemName: "character.book.closed")) { [weak self] _ in self?.epubLookup(nil) },
            UIAction(title: "分享", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in self?.epubShare(nil) },
        ]
    }

    override var canBecomeFirstResponder: Bool { true }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        [#selector(epubCopy(_:)), #selector(epubReplace(_:)), #selector(epubLookup(_:)), #selector(epubShare(_:))].contains(action)
    }

    @objc func epubCopy(_ sender: Any?) {
        UIPasteboard.general.string = selectedText
        onDismiss?()
    }

    @objc func epubReplace(_ sender: Any?) {
        let word = selectedText
        guard !word.isEmpty else { onDismiss?(); return }
        onReplace?(word, paragraph)
    }

    @objc func epubLookup(_ sender: Any?) {
        let word = selectedText
        onDismiss?()
        guard !word.isEmpty else { return }
        onLookup?(word)
    }

    @objc func epubShare(_ sender: Any?) {
        let word = selectedText
        let anchor = menuAnchor
        onDismiss?()
        guard !word.isEmpty else { return }
        onShare?(word, anchor)
    }

    // MARK: 选择柄

    /// 一根竖线加一个圆点：起点的圆点在上，终点的在下（和系统选字一样）。触摸区比画出来的大一圈。
    final class Handle: UIView {
        let isStart: Bool
        private let bar = CALayer()
        private let knob = CALayer()
        private static let knobSize: CGFloat = 10
        private static let touchPadding: CGFloat = 18
        private(set) var lineMidY: CGFloat = 0
        private(set) var anchor: CGPoint = .zero
        var color: UIColor = .systemBlue {
            didSet {
                bar.backgroundColor = color.cgColor
                knob.backgroundColor = color.cgColor
            }
        }

        init(isStart: Bool) {
            self.isStart = isStart
            super.init(frame: .zero)
            backgroundColor = .clear
            knob.cornerRadius = Self.knobSize / 2
            layer.addSublayer(bar)
            layer.addSublayer(knob)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        /// 摆到一行的起点（或终点）：line 的 x 是竖线位置，y、height 是这一行字的上下沿。
        func place(line: CGRect) {
            let pad = Self.touchPadding
            let knob = Self.knobSize
            frame = CGRect(x: line.minX - pad, y: line.minY - knob - pad, width: pad * 2, height: line.height + knob * 2 + pad * 2)
            lineMidY = line.midY
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bar.frame = CGRect(x: pad - 1, y: knob + pad, width: 2, height: line.height)
            let knobY = isStart ? pad + 1 : knob + pad + line.height - 1
            self.knob.frame = CGRect(x: pad - knob / 2, y: knobY, width: knob, height: knob)
            CATransaction.commit()
            anchor = CGPoint(x: line.minX, y: isStart ? line.minY : line.maxY)
        }
    }
}

/// iOS 16 起的编辑菜单（UIEditMenuInteraction 的代理只能在 iOS 16 上声明，单独放一个类）。
@available(iOS 16.0, *)
@MainActor
final class EPUBEditMenuDriver: NSObject, @preconcurrency UIEditMenuInteractionDelegate {
    weak var owner: EPUBTextSelectionOverlay?
    weak var interaction: UIEditMenuInteraction?

    init(owner: EPUBTextSelectionOverlay) {
        self.owner = owner
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        UIMenu(children: owner?.menuActions() ?? [])
    }
}

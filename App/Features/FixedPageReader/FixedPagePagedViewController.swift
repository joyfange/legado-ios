// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Features/FixedPageReader/Paged/ (FixedPagePagedViewController, FixedPageSpreadViewController,
// FixedPagePageViewController, FixedPageTransitionViewController; ported and adapted from Aidoku);
// adapted for 墨卷 (Legado iOS): iOS 15 APIs, simplified Chinese text. See THIRD_PARTY_NOTICES.md.

import UIKit

// MARK: - Paged reader (RTL / LTR / vertical)
//
// 一个 `UIPageViewController` 翻全书的页（或跨页）。支持单页、双页（封面单页偏移）、切分双页大图，
// 首尾是提示卡片（改自 Aidoku）。

final class FixedPagePagedViewController: UIViewController, FixedPageModeReader,
    UIPageViewControllerDataSource, UIPageViewControllerDelegate {

    private let controlTapDelegate = FixedPageReaderControlTapDelegate()

    weak var container: FixedPageReaderContainer?

    private let configuration: FixedPageReaderConfiguration
    private let targetWidth: FixedPageTargetWidth
    private var rawPages: [FixedPage] = []
    private var displayPages: [FixedPage] = []
    private var spreads: [[FixedPage]] = []
    private var currentSpreadIndex = 0
    private let pageVC: UIPageViewController
    /// 每个跨页离开时的缩放，翻回来时还是那样。按跨页序号记，跨页重排后作废。
    private var spreadZooms: [Int: FixedPageSpreadViewController.Zoom] = [:]
    private var spreadsGeneration = 0
    private var controlsShown = false
    /// 当前的跨页是不是按双页排的（自动双页随横竖屏变化时比较）。
    private var spreadsBuiltForDoublePages = false

    init(configuration: FixedPageReaderConfiguration, targetWidth: FixedPageTargetWidth) {
        self.configuration = configuration
        self.targetWidth = targetWidth
        let orientation: UIPageViewController.NavigationOrientation = configuration.navigationAxis == .vertical ? .vertical : .horizontal
        pageVC = UIPageViewController(transitionStyle: .scroll, navigationOrientation: orientation,
                                      options: [.interPageSpacing: configuration.pageSpacing])
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        pageVC.dataSource = self
        pageVC.delegate = self
        addChild(pageVC)
        pageVC.view.frame = view.bounds
        pageVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pageVC.view)
        pageVC.didMove(toParent: self)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = controlTapDelegate
        tap.numberOfTapsRequired = 1
        view.addGestureRecognizer(tap)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 自动双页：横竖屏变化时重排跨页。
        // 按「上次是按双页排的」判断，不按「有没有两页的跨页」：只有一页（或封面单页偏移后只剩单页）的书
        // 横屏时永远没有两页的跨页，以前每次布局（菜单出现、消失）都重排一次，缩放被重置、页面闪一下。
        if configuration.pageSpreadLayout == .auto, !displayPages.isEmpty {
            if spreadsBuiltForDoublePages != shouldDisplayDoublePages {
                let currentPage = currentPageIndex()
                buildSpreads()
                goToPage(currentPage, animated: false)
            }
        }
    }

    // MARK: FixedPageModeReader

    func setPages(_ pages: [FixedPage], startPage: Int) {
        rawPages = pages
        displayPages = processSplitPages(pages)
        buildSpreads()
        guard !spreads.isEmpty else { return }
        let target = spreadIndex(forPageIndex: startPage)
        currentSpreadIndex = target
        if let controller = makeViewController(forSpread: target) {
            pageVC.setViewControllers([controller], direction: .forward, animated: false)
        }
        reportPageProgress()
    }

    func currentPageIndex() -> Int {
        guard spreads.indices.contains(currentSpreadIndex) else { return 0 }
        return spreads[currentSpreadIndex].first?.id ?? 0
    }

    func setControlsShown(_ shown: Bool) {
        controlsShown = shown
        for case let spread as FixedPageSpreadViewController in pageVC.viewControllers ?? [] {
            spread.controlsShown = shown
        }
    }

    func goToPage(_ index: Int, animated: Bool) {
        let target = spreadIndex(forPageIndex: index)
        guard spreads.indices.contains(target), let controller = makeViewController(forSpread: target) else { return }
        let direction: UIPageViewController.NavigationDirection = target > currentSpreadIndex ? forwardDirection : backwardDirection
        currentSpreadIndex = target
        pageVC.setViewControllers([controller], direction: direction, animated: animated)
        reportPageProgress()
    }

    // MARK: Split & spreads

    /// 自动切分双页大图：横版的宽图拆成两页（从右到左时先右半再左半）。只拆宽图（`FixedPage.isWide`），竖版的页原样。
    private func processSplitPages(_ pages: [FixedPage]) -> [FixedPage] {
        guard configuration.splitWideImages else { return pages }
        let isRTL = usesRightToLeftProgression
        var result: [FixedPage] = []
        for page in pages {
            guard page.isWide else {
                result.append(page)
                continue
            }
            var firstHalf = page
            var secondHalf = page
            firstHalf.subPageSide = isRTL ? .right : .left
            secondHalf.subPageSide = isRTL ? .left : .right
            result.append(firstHalf)
            result.append(secondHalf)
        }
        return result
    }

    private var shouldDisplayDoublePages: Bool {
        switch configuration.pageSpreadLayout {
        case .single: return false
        case .double: return true
        case .auto: return view.bounds.width > view.bounds.height
        }
    }

    private func buildSpreads() {
        spreadsGeneration += 1
        spreadZooms = [:]
        spreadsBuiltForDoublePages = shouldDisplayDoublePages
        guard !displayPages.isEmpty else {
            spreads = []
            return
        }
        guard shouldDisplayDoublePages else {
            spreads = displayPages.map { [$0] }
            return
        }
        var newSpreads: [[FixedPage]] = []
        var index = 0
        // 封面单页偏移：第一页单独一页。
        if configuration.pageOffset, index < displayPages.count {
            newSpreads.append([displayPages[index]])
            index += 1
        }
        while index < displayPages.count {
            if index + 1 < displayPages.count {
                newSpreads.append([displayPages[index], displayPages[index + 1]])
                index += 2
            } else {
                newSpreads.append([displayPages[index]])
                index += 1
            }
        }
        spreads = newSpreads
    }

    private func spreadIndex(forPageIndex pageIndex: Int) -> Int {
        if let index = spreads.firstIndex(where: { spread in spread.contains { $0.id == pageIndex } }) { return index }
        return min(max(0, pageIndex), max(0, spreads.count - 1))
    }

    private func reportPageProgress() {
        container?.reader(didMoveToPage: currentPageIndex(), total: rawPages.count)
    }

    // MARK: View controller factory

    private func makeViewController(forSpread index: Int) -> UIViewController? {
        guard spreads.indices.contains(index) else { return nil }
        let spread = FixedPageSpreadViewController(spreadIndex: index, pages: spreads[index],
                                                   configuration: configuration, targetWidth: targetWidth.value)
        spread.restoredZoom = spreadZooms[index]
        spread.controlsShown = controlsShown
        let generation = spreadsGeneration
        spread.onDisappear = { [weak self] spread in
            // 跨页重排之前的（换了旋转方向等）：这个序号已经是别的跨页了。
            guard let self, self.spreadsGeneration == generation else { return }
            self.spreadZooms[spread.spreadIndex] = spread.currentZoom
        }
        return spread
    }

    private var usesRightToLeftProgression: Bool {
        configuration.progression == .rightToLeft
    }

    private var forwardDirection: UIPageViewController.NavigationDirection {
        usesRightToLeftProgression ? .reverse : .forward
    }

    private var backwardDirection: UIPageViewController.NavigationDirection {
        usesRightToLeftProgression ? .forward : .reverse
    }

    private func advance() {
        let next = currentSpreadIndex + 1
        if next >= spreads.count {
            container?.readerRequestsNextChapter()
        } else if let controller = makeViewController(forSpread: next) {
            currentSpreadIndex = next
            pageVC.setViewControllers([controller], direction: forwardDirection, animated: true)
            reportPageProgress()
        }
    }

    private func goBack() {
        let previous = currentSpreadIndex - 1
        if previous < 0 {
            container?.readerRequestsPreviousChapter()
        } else if let controller = makeViewController(forSpread: previous) {
            currentSpreadIndex = previous
            pageVC.setViewControllers([controller], direction: backwardDirection, animated: true)
            reportPageProgress()
        }
    }

    /// 点按区域：默认九宫格（左边上一页、右边下一页、中间菜单，从右到左时左右对调）；
    /// 「两侧都翻下一页」打开时左右两侧都是下一页，中间菜单。
    static func tapAction(at point: CGPoint, in size: CGSize, isRTL: Bool, bothSidesNext: Bool) -> FixedPageTapAction {
        guard size.width > 0, size.height > 0 else { return .none }
        // 自定义点击区域（Yuedu「翻页区块编辑」）：按设置里九个格子的动作。
        if let custom = FixedPageGlobalSettings.customTapZoneActions(isRTL: isRTL) {
            guard let zone = FixedPageTapZones.zoneIndex(x: Double(point.x), y: Double(point.y),
                                                         width: Double(size.width), height: Double(size.height)) else { return .none }
            return FixedPageTapAction(code: custom[zone])
        }
        if bothSidesNext {
            let xFraction = point.x / size.width
            return (0.3...0.7).contains(xFraction) ? .toggleMenu : .nextPage
        }
        let column = min(2, max(0, Int(point.x / size.width * 3)))
        let row = min(2, max(0, Int(point.y / size.height * 3)))
        // 九宫格（从左到右）：上 ← ← →，中 ← 菜单 →，下 ← → →。
        let zones: [FixedPageTapAction] = [.previousPage, .previousPage, .nextPage,
                                           .previousPage, .toggleMenu, .nextPage,
                                           .previousPage, .nextPage, .nextPage]
        let mirroredColumn = isRTL ? 2 - column : column
        return zones[row * 3 + mirroredColumn]
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let action = Self.tapAction(at: gesture.location(in: view), in: view.bounds.size,
                                    isRTL: usesRightToLeftProgression,
                                    bothSidesNext: FixedPageGlobalSettings.tapBothSidesNextPage)
        // 菜单开着时，翻页的点按只收起菜单。
        if action.turnsPage, container?.readerHideControlsForPageTurn() == true { return }
        switch action {
        case .none: break
        case .toggleMenu: container?.readerToggleControls()
        case .previousPage: goBack()
        case .nextPage: advance()
        case .previousChapter: container?.readerRequestsPreviousChapter()
        case .nextChapter: container?.readerRequestsNextChapter()
        case .bookmark: container?.readerToggleBookmark()
        case .tableOfContents: container?.readerShowTableOfContents()
        }
    }

    // MARK: UIPageViewControllerDataSource / Delegate

    func pageViewController(_ pageViewController: UIPageViewController,
                            viewControllerBefore viewController: UIViewController) -> UIViewController? {
        if let transition = viewController as? FixedPageTransitionViewController {
            switch transition.direction {
            case .next: return makeViewController(forSpread: spreads.count - 1)
            case .previous:
                container?.readerRequestsPreviousChapter()
                return nil
            }
        }
        guard let spread = viewController as? FixedPageSpreadViewController else { return nil }
        let target = usesRightToLeftProgression ? spread.spreadIndex + 1 : spread.spreadIndex - 1
        return controller(forTarget: target)
    }

    func pageViewController(_ pageViewController: UIPageViewController,
                            viewControllerAfter viewController: UIViewController) -> UIViewController? {
        if let transition = viewController as? FixedPageTransitionViewController {
            switch transition.direction {
            case .next:
                container?.readerRequestsNextChapter()
                return nil
            case .previous: return makeViewController(forSpread: 0)
            }
        }
        guard let spread = viewController as? FixedPageSpreadViewController else { return nil }
        let target = usesRightToLeftProgression ? spread.spreadIndex - 1 : spread.spreadIndex + 1
        return controller(forTarget: target)
    }

    private func controller(forTarget target: Int) -> UIViewController? {
        if target < 0 { return FixedPageTransitionViewController(direction: .previous) }
        if target >= spreads.count { return FixedPageTransitionViewController(direction: .next) }
        return makeViewController(forSpread: target)
    }

    func pageViewController(_ pageViewController: UIPageViewController,
                            willTransitionTo pendingViewControllers: [UIViewController]) {
        // 只有滑动翻页会调这里（setViewControllers 不会）。
        container?.readerHideControlsForPageTurn()
        for case let spread as FixedPageSpreadViewController in pendingViewControllers {
            spread.controlsShown = controlsShown
        }
    }

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed else { return }
        if let current = pageViewController.viewControllers?.first as? FixedPageSpreadViewController {
            currentSpreadIndex = current.spreadIndex
            reportPageProgress()
        }
    }
}

/// 翻页模式的点按动作。
enum FixedPageTapAction: Equatable {
    case none
    case toggleMenu
    case previousPage
    case nextPage
    case previousChapter
    case nextChapter
    case bookmark
    case tableOfContents

    /// 自定义点击区域里存的动作编号（`FixedPageTapZones`）。
    init(code: Int) {
        switch code {
        case FixedPageTapZones.menu: self = .toggleMenu
        case FixedPageTapZones.nextPage: self = .nextPage
        case FixedPageTapZones.previousPage: self = .previousPage
        case FixedPageTapZones.nextChapter: self = .nextChapter
        case FixedPageTapZones.previousChapter: self = .previousChapter
        case FixedPageTapZones.bookmark: self = .bookmark
        case FixedPageTapZones.tableOfContents: self = .tableOfContents
        default: self = .none
        }
    }

    var turnsPage: Bool {
        switch self {
        case .previousPage, .nextPage, .previousChapter, .nextChapter: return true
        case .none, .toggleMenu, .bookmark, .tableOfContents: return false
        }
    }
}

// MARK: - Spread
//
// 一次显示的内容：一页，或并排两页。跨页是唯一的缩放层，双指、双击缩放整个跨页；缩放停下后 PDF 页按新倍数重画。

final class FixedPageSpreadViewController: UIViewController {
    /// 跨页离开时的缩放，回来时恢复。
    struct Zoom: Equatable {
        let scale: CGFloat
        let contentOffset: CGPoint
        /// 缩放只在当时的尺寸下有意义。
        let viewportSize: CGSize
    }

    let spreadIndex: Int
    let pages: [FixedPage]
    let configuration: FixedPageReaderConfiguration
    let targetWidth: CGFloat

    /// 要恢复的缩放。第一张图显示时才套用，看不到先显示适配大小再跳。
    var restoredZoom: Zoom?
    var onDisappear: ((FixedPageSpreadViewController) -> Void)?
    /// 阅读器菜单开着，原文字识别按钮可以显示。
    var controlsShown = false {
        didSet { updateLiveTextButtons() }
    }

    /// 要记住的缩放；适配大小时为 nil。
    var currentZoom: Zoom? {
        if let restoredZoom { return restoredZoom }
        guard FixedPageZoom.isZoomedIn(zoomView.zoomScale), laidOutSize != .zero else { return nil }
        return Zoom(scale: zoomView.zoomScale, contentOffset: zoomView.contentOffset, viewportSize: laidOutSize)
    }

    private let zoomView = FixedPageZoomableScrollView()
    private let stackView = UIStackView()
    private(set) var pageControllers: [FixedPagePageViewController] = []
    /// 上次布局的尺寸。只有尺寸变了（旋转、分屏）才重置缩放；菜单出现消失引起的布局不动它。
    private var laidOutSize: CGSize = .zero

    init(spreadIndex: Int, pages: [FixedPage], configuration: FixedPageReaderConfiguration, targetWidth: CGFloat) {
        self.spreadIndex = spreadIndex
        self.pages = pages
        self.configuration = configuration
        self.targetWidth = targetWidth
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        zoomView.frame = view.bounds
        zoomView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 图片出来之前没有东西可缩放：加载圈、重试按钮不动。
        zoomView.zoomEnabled = false
        zoomView.onZoomSettled = { [weak self] scale in self?.zoomDidSettle(atScale: scale) }
        zoomView.onZoomScaleChanged = { [weak self] _ in self?.updateLiveTextButtons() }
        view.addSubview(zoomView)

        stackView.axis = .horizontal
        stackView.distribution = .fillEqually
        stackView.alignment = .fill
        stackView.spacing = 0
        zoomView.zoomView = stackView
        installPages()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = zoomView.bounds.size
        guard size.width > 0, size.height > 0, size != laidOutSize else { return }
        laidOutSize = size
        zoomView.resetZoom()
        stackView.frame = CGRect(origin: .zero, size: size)
        zoomView.contentSize = size
        zoomDidSettle(atScale: 1)
        restoreZoomIfReady()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onDisappear?(self)
    }

    /// 页面按显示的倍数重画：放大时更清楚，回到适配大小时用 1 倍的图。
    func zoomDidSettle(atScale scale: CGFloat) {
        for page in pageControllers { page.refineImage(forZoomScale: scale) }
    }

    private func installPages() {
        let isRTL = configuration.progression == .rightToLeft
        let pageTargetWidth = pages.count > 1 ? targetWidth / 2 : targetWidth
        var controllers = pages.map { page -> FixedPagePageViewController in
            let controller = FixedPagePageViewController(page: page, configuration: configuration, targetWidth: pageTargetWidth)
            controller.onImageLoaded = { [weak self] in self?.pageDidShowImage() }
            return controller
        }
        // 从右到左时，两页里页码小的在右边。
        if isRTL, controllers.count == 2 { controllers.reverse() }
        // 两页在书脊处对齐。
        if controllers.count == 2 {
            controllers[0].spineSide = .right
            controllers[1].spineSide = .left
        }
        pageControllers = controllers
        for controller in pageControllers {
            addChild(controller)
            stackView.addArrangedSubview(controller.view)
            controller.didMove(toParent: self)
        }
        updateLiveTextButtons()
    }

    private func pageDidShowImage() {
        zoomView.zoomEnabled = configuration.isZoomEnabled
        restoreZoomIfReady()
        // 放大状态下才到的页面，按这个倍数重画。
        zoomDidSettle(atScale: zoomView.zoomScale)
    }

    /// 能恢复时才恢复：已经有图，并且尺寸和当时一样。
    private func restoreZoomIfReady() {
        guard let zoom = restoredZoom, zoomView.zoomEnabled, zoom.viewportSize == laidOutSize else { return }
        restoredZoom = nil
        zoomView.setZoomScale(zoom.scale, animated: false)
        zoomView.contentOffset = zoom.contentOffset
        zoomDidSettle(atScale: zoom.scale)
    }

    private func updateLiveTextButtons() {
        let shows = FixedPageZoom.showsLiveTextButton(controlsShown: controlsShown, zoomScale: zoomView.zoomScale)
        for page in pageControllers { page.setShowsLiveTextButton(shows) }
    }
}

// MARK: - Page
//
// 跨页里的一页：整张图适配到这一页的格子里，加载时转圈，失败时显示重试按钮，支持原文字识别。
// 它自己不缩放；跨页缩放后让它按倍数重画（`refineImage(forZoomScale:)`）。

final class FixedPagePageViewController: UIViewController {
    /// 双页时书脊在这一页的哪一边：这一页贴着书脊，而不是在自己那一半的中间。
    enum SpineSide {
        case none
        case left
        case right
    }

    private let page: FixedPage
    private let configuration: FixedPageReaderConfiguration
    private let targetWidth: CGFloat

    var onImageLoaded: (() -> Void)?
    var spineSide: SpineSide = .none {
        didSet { if isViewLoaded { layoutImage() } }
    }

    let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let retryButton = UIButton(type: .system)
    private var loadTask: Task<Void, Never>?
    private var refineTask: Task<Void, Never>?
    private var liveText: FixedPageLiveText?
    private var showsLiveTextButton = false
    /// 1 倍的图，缩回来时换回它。
    private var baseImage: UIImage?
    /// 当前显示的图是按几倍宽度画的。
    private var renderedWidthMultiple: CGFloat = 1
    private var loadedDisplayScale: CGFloat = 0

    init(page: FixedPage, configuration: FixedPageReaderConfiguration, targetWidth: CGFloat) {
        self.page = page
        self.configuration = configuration
        self.targetWidth = targetWidth
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        view.addSubview(imageView)
        if configuration.isLiveTextEnabled {
            imageView.isUserInteractionEnabled = true
            liveText = FixedPageLiveText(imageView: imageView)
        }

        spinner.color = .white
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)

        retryButton.setTitle("加载失败，点击重试", for: .normal)
        retryButton.setTitleColor(.white, for: .normal)
        retryButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.isHidden = true
        retryButton.addTarget(self, action: #selector(retry), for: .touchUpInside)
        view.addSubview(retryButton)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            retryButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            retryButton.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        load()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // 按需画出的页面（PDF）是按当时屏幕倍数画的位图，换了倍数的屏幕要重画。
        guard page.renderSource.isRasterizedOnDemand, loadedDisplayScale > 0,
              traitCollection.displayScale > 0, traitCollection.displayScale != loadedDisplayScale else { return }
        load()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutImage()
    }

    /// 整页适配到格子里（翻页模式的 fitPage）居中；双页时贴着书脊。
    private func layoutImage() {
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0 else { return }
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let originX: CGFloat
        switch spineSide {
        case .none: originX = (bounds.width - size.width) / 2
        case .left: originX = 0
        case .right: originX = bounds.width - size.width
        }
        imageView.frame = CGRect(origin: CGPoint(x: originX, y: (bounds.height - size.height) / 2), size: size)
    }

    private var renderScale: CGFloat {
        traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    }

    private func load() {
        retryButton.isHidden = true
        loadTask?.cancel()
        let renderScale = self.renderScale
        loadedDisplayScale = renderScale
        // 已经在内存里的页面立即显示，不先露出一帧黑底。
        if let image = FixedPageImageLoader.cachedImage(for: page, targetWidth: targetWidth, renderScale: renderScale,
                                                        cropBorders: configuration.cropBorders) {
            spinner.stopAnimating()
            show(image)
            return
        }
        spinner.startAnimating()
        let page = self.page
        let targetWidth = self.targetWidth
        let cropBorders = configuration.cropBorders
        loadTask = Task { [weak self] in
            let image = await FixedPageImageLoader.loadImage(for: page, targetWidth: targetWidth,
                                                             renderScale: renderScale, cropBorders: cropBorders)
            guard let self, !Task.isCancelled else { return }
            self.spinner.stopAnimating()
            if let image {
                self.show(image)
            } else {
                self.retryButton.isHidden = false
            }
        }
    }

    private func show(_ image: UIImage) {
        baseImage = image
        renderedWidthMultiple = 1
        imageView.image = image
        layoutImage()
        onImageLoaded?()
        liveText?.analyze(image)
    }

    /// PDF 页按跨页的缩放倍数重画，缩回适配大小时换回 1 倍的图。图片页没有更多细节，不动。
    func refineImage(forZoomScale zoomScale: CGFloat) {
        guard page.renderSource.isRasterizedOnDemand, targetWidth > 0, baseImage != nil else { return }
        if zoomScale <= 1.05 {
            refineTask?.cancel()
            if renderedWidthMultiple > 1 {
                imageView.image = baseImage
                renderedWidthMultiple = 1
            }
            return
        }
        let renderScale = self.renderScale
        guard renderScale > 0 else { return }
        // 宽度最多 2000 像素；细长页再按总像素、高度限（和 `PDFPageRasterizer` 里的上限一致），超过的放大不再重画。
        let aspectRatio = Double(baseImage.map { $0.size.width > 0 ? $0.size.height / $0.size.width : 0 } ?? 0)
        let maxPointWidth = CGFloat(LocalFixedPageBook.maxRasterPointWidth(aspectRatio: aspectRatio, scale: Double(renderScale),
                                                                           maxPixelWidth: Double(FixedPageImageLoader.maxRasterPixelWidth)))
        let desiredWidth = min(targetWidth * zoomScale, maxPointWidth)
        guard desiredWidth > targetWidth * renderedWidthMultiple * 1.2 else { return }
        refineTask?.cancel()
        let page = self.page
        let baseWidth = targetWidth
        let cropBorders = configuration.cropBorders
        refineTask = Task { [weak self] in
            let image = await FixedPageImageLoader.loadImage(for: page, targetWidth: desiredWidth,
                                                             renderScale: renderScale, cropBorders: cropBorders)
            guard let self, !Task.isCancelled, let image else { return }
            self.imageView.image = image
            self.renderedWidthMultiple = desiredWidth / baseWidth
        }
    }

    func setShowsLiveTextButton(_ shows: Bool) {
        guard shows != showsLiveTextButton else { return }
        showsLiveTextButton = shows
        liveText?.setShowsButton(shows)
    }

    @objc private func retry() { load() }
}

// MARK: - Transition page
//
// 翻页模式首尾的提示卡片（改自 Aidoku 的 ReaderInfoPageView）。

final class FixedPageTransitionViewController: UIViewController {
    enum Direction {
        case next
        case previous
    }

    let direction: Direction

    init(direction: Direction) {
        self.direction = direction
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        let icon = UIImageView()
        icon.tintColor = .systemGray
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.heightAnchor.constraint(equalToConstant: 44).isActive = true
        icon.widthAnchor.constraint(equalToConstant: 44).isActive = true

        let titleLabel = UILabel()
        titleLabel.font = .systemFont(ofSize: 18, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2

        switch direction {
        case .next:
            icon.image = UIImage(systemName: "forward.end.circle")
            titleLabel.text = "已经是最后一页"
        case .previous:
            icon.image = UIImage(systemName: "backward.end.circle")
            titleLabel.text = "已经是第一页"
        }
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(titleLabel)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32)
        ])
    }
}

// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Features/FixedPageReader/Webtoon/ (FixedPageWebtoonViewController, FixedPageWebtoonCell,
// FixedPageWebtoonLayout; adapted from Aidoku's webtoon reader and VerticalContentOffsetPreservingLayout);
// adapted for 墨卷 (Legado iOS): iOS 15 APIs, one document per book. See THIRD_PARTY_NOTICES.md.

import UIKit

// MARK: - Webtoon reader (continuous vertical scroll)
//
// 全书的页连成一条往下滚。CADisplayLink 自动滚动（手指按住时暂停）；双指和双击缩放通过布局实现
// （`FixedPageWebtoonLayout.zoomScale`）：列表本身变大，放大后能上下左右拖动，双指缩放始终跟着手指。

final class FixedPageWebtoonViewController: UIViewController, FixedPageModeReader,
    UICollectionViewDataSource, UICollectionViewDelegate {

    private let controlTapDelegate = FixedPageReaderControlTapDelegate()

    weak var container: FixedPageReaderContainer?

    private(set) var configuration: FixedPageReaderConfiguration
    private let targetWidth: FixedPageTargetWidth
    private(set) var pages: [FixedPage] = []
    let layout: FixedPageWebtoonLayout
    private(set) lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private var currentIndex = 0

    // 自动滚动
    private var autoScrollDisplayLink: CADisplayLink?
    private(set) var isAutoScrolling = false {
        didSet {
            if oldValue != isAutoScrolling { container?.readerAutoScrollStateChanged(isAutoScrolling) }
            updateContentScrolling()
        }
    }
    private var isPausedByTouch = false {
        didSet { updateContentScrolling() }
    }
    /// 手指在拖，或者松手后还在滑。
    private var isFingerScrolling = false {
        didSet { updateContentScrolling() }
    }
    /// 页面在自动滚动按钮下面移动，按钮变淡。
    private var isContentScrolling = false {
        didSet {
            if oldValue != isContentScrolling { container?.readerContentScrollingChanged(isContentScrolling) }
        }
    }

    private func updateContentScrolling() {
        isContentScrolling = isFingerScrolling || (isAutoScrolling && !isPausedByTouch)
    }

    // 缩放
    private struct ZoomAnimation {
        let fromScale: CGFloat
        let toScale: CGFloat
        /// 动画期间保持在视野里的那个点（未缩放内容的坐标）……
        let anchor: CGPoint
        /// ……在屏幕上从这里移到那里。
        let fromPoint: CGPoint
        let toPoint: CGPoint
        var startTime: CFTimeInterval?
    }
    private static let zoomAnimationDuration: CFTimeInterval = 0.3
    private var pinchStartScale: CGFloat = 1
    private var pinchAnchor: CGPoint = .zero
    private var zoomAnimation: ZoomAnimation?
    private var zoomAnimationLink: CADisplayLink?
    /// 正在双指或双击缩放：页码等缩放停下再更新。
    private var isZooming = false
    private var controlsShown = false
    private var lastDisplayScale: CGFloat = 0

    init(configuration: FixedPageReaderConfiguration, targetWidth: FixedPageTargetWidth) {
        self.configuration = configuration
        self.targetWidth = targetWidth
        self.layout = FixedPageWebtoonLayout(configuration: configuration)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopAutoScroll()
        cancelZoomAnimation()
        // 正在惯性滑动时关掉阅读器，收不到「滑动结束」。
        isFingerScrolling = false
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .clear
        collectionView.showsVerticalScrollIndicator = false
        collectionView.alwaysBounceVertical = true
        collectionView.contentInsetAdjustmentBehavior = .never
        // 点状态栏不回到开头（伸手点右上角时很容易误触）。
        collectionView.scrollsToTop = false
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(FixedPageWebtoonCell.self, forCellWithReuseIdentifier: FixedPageWebtoonCell.reuseID)
        view.addSubview(collectionView)

        // 单击通过 delegate 等下面的双击失败。
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = controlTapDelegate
        collectionView.addGestureRecognizer(tap)

        if configuration.isZoomEnabled {
            collectionView.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:))))
            collectionView.addGestureRecognizer(FixedPageDoubleTapZoomGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:))))
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // 布局把每页边缘对齐到像素网格；换了屏幕倍数要重新对齐。
        let scale = traitCollection.displayScale
        if scale > 0, scale != lastDisplayScale {
            lastDisplayScale = scale
            layout.invalidateLayout()
        }
    }

    // MARK: FixedPageModeReader

    func setPages(_ pages: [FixedPage], startPage: Int) {
        self.pages = pages
        cancelZoomAnimation()
        layout.zoomScale = 1
        layout.clearRatios()
        currentIndex = max(0, min(startPage, max(0, pages.count - 1)))
        collectionView.reloadData()
        collectionView.layoutIfNeeded()
        if pages.indices.contains(currentIndex) {
            collectionView.scrollToItem(at: IndexPath(item: currentIndex, section: 0), at: .top, animated: false)
        }
        container?.reader(didMoveToPage: currentIndex, total: pages.count)
    }

    func currentPageIndex() -> Int { currentIndex }

    func goToPage(_ index: Int, animated: Bool) {
        guard pages.indices.contains(index) else { return }
        collectionView.scrollToItem(at: IndexPath(item: index, section: 0), at: .top, animated: animated)
        if !animated {
            // 没有动画时 scrollViewDidScroll 可能因为偏移恰好没变而不调用：直接报告。
            currentIndex = index
            container?.reader(didMoveToPage: index, total: pages.count)
        }
    }

    func setControlsShown(_ shown: Bool) {
        controlsShown = shown
        updateLiveTextButtons()
    }

    private var showsLiveTextButton: Bool {
        FixedPageZoom.showsLiveTextButton(controlsShown: controlsShown, zoomScale: layout.zoomScale)
    }

    private func updateLiveTextButtons() {
        guard isViewLoaded else { return }
        let shows = showsLiveTextButton
        for case let cell as FixedPageWebtoonCell in collectionView.visibleCells {
            cell.setShowsLiveTextButton(shows)
        }
    }

    // MARK: Auto scroll

    func toggleAutoScroll() {
        if isAutoScrolling { stopAutoScroll() } else { startAutoScroll() }
    }

    func startAutoScroll() {
        guard autoScrollDisplayLink == nil else { return }
        isAutoScrolling = true
        isPausedByTouch = false
        let link = CADisplayLink(target: FixedPageDisplayLinkProxy(self), selector: #selector(FixedPageDisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        autoScrollDisplayLink = link
    }

    /// 就地改速度：每一帧都读设置，正在滚动的下一帧就用新速度，不用重新开始。
    func setAutoScrollSpeed(_ speed: Int) {
        configuration.autoScrollSpeed = speed
    }

    func stopAutoScroll() {
        autoScrollDisplayLink?.invalidate()
        autoScrollDisplayLink = nil
        isAutoScrolling = false
        isPausedByTouch = false
    }

    fileprivate func displayLinkTicked(_ link: CADisplayLink) {
        if link === zoomAnimationLink {
            stepZoomAnimation(link)
        } else if link === autoScrollDisplayLink {
            handleAutoScrollTick(link)
        } else {
            link.invalidate()
        }
    }

    private func handleAutoScrollTick(_ link: CADisplayLink) {
        guard isAutoScrolling, !isPausedByTouch else { return }
        let step = Self.autoScrollStep(speedSetting: configuration.autoScrollSpeed,
                                       frameInterval: link.targetTimestamp - link.timestamp)
        let newOffset = collectionView.contentOffset.y + step
        let maxOffset = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        if newOffset >= maxOffset {
            collectionView.contentOffset.y = maxOffset
            stopAutoScroll()
            container?.readerRequestsNextChapter()
        } else {
            collectionView.contentOffset.y = newOffset
        }
    }

    /// 一帧滚动多少点。速度按 60Hz 每帧的距离调的，按实际帧间隔换算，120Hz 屏幕上每秒的距离不变。
    nonisolated static func autoScrollStep(speedSetting: Int, frameInterval: CFTimeInterval) -> CGFloat {
        CGFloat(max(1, speedSetting)) * 0.8 * CGFloat(frameInterval * 60)
    }

    // MARK: Pinch & double-tap zoom

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            cancelZoomAnimation()
            stopAutoScroll()
            isZooming = true
            // 偏移只由缩放来改：停掉惯性滑动和列表自己的拖动。
            collectionView.setContentOffset(collectionView.contentOffset, animated: false)
            collectionView.panGestureRecognizer.isEnabled = false
            pinchStartScale = layout.zoomScale
            let point = gesture.location(in: collectionView)
            pinchAnchor = CGPoint(x: point.x / pinchStartScale, y: point.y / pinchStartScale)
        case .changed:
            let scale = min(max(pinchStartScale * gesture.scale, 1), FixedPageZoom.maximumScale)
            applyZoom(scale, keeping: pinchAnchor, at: viewportLocation(of: gesture))
        case .ended, .cancelled, .failed:
            collectionView.panGestureRecognizer.isEnabled = true
            zoomDidSettle()
        default:
            break
        }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        stopAutoScroll()
        let scale = layout.zoomScale
        let middle = CGPoint(x: collectionView.bounds.width / 2, y: collectionView.bounds.height / 2)
        if scale > 1.01 {
            // 回到适配宽度，屏幕中间的内容留在中间。
            let offset = collectionView.contentOffset
            let anchor = CGPoint(x: (offset.x + middle.x) / scale, y: (offset.y + middle.y) / scale)
            animateZoom(to: 1, keeping: anchor, from: middle, to: middle)
        } else {
            // 放大 2 倍，点的地方移到屏幕中间。
            let point = gesture.location(in: collectionView)
            let anchor = CGPoint(x: point.x / scale, y: point.y / scale)
            animateZoom(to: FixedPageZoom.doubleTapScale, keeping: anchor, from: viewportLocation(of: gesture), to: middle)
        }
    }

    /// 手势在列表可见区域里的位置。
    private func viewportLocation(of gesture: UIGestureRecognizer) -> CGPoint {
        let point = gesture.location(in: collectionView)
        return CGPoint(x: point.x - collectionView.contentOffset.x, y: point.y - collectionView.contentOffset.y)
    }

    /// 按 `scale` 排版，未缩放内容里的 `anchor` 点放在可见区域的 `viewportPoint`。
    private func applyZoom(_ scale: CGFloat, keeping anchor: CGPoint, at viewportPoint: CGPoint) {
        layout.zoomScale = scale
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        collectionView.contentOffset = Self.zoomedContentOffset(anchor: anchor, scale: scale, viewportPoint: viewportPoint,
                                                                contentSize: collectionView.contentSize,
                                                                viewportSize: collectionView.bounds.size)
        updateLiveTextButtons()
    }

    /// 让 `anchor` 在 `scale` 倍时位于 `viewportPoint` 的偏移，限制在可滚动范围里（列表没有内边距，从 0 开始）。
    nonisolated static func zoomedContentOffset(anchor: CGPoint, scale: CGFloat, viewportPoint: CGPoint,
                                                contentSize: CGSize, viewportSize: CGSize) -> CGPoint {
        let maxX = max(0, contentSize.width - viewportSize.width)
        let maxY = max(0, contentSize.height - viewportSize.height)
        return CGPoint(x: min(max(0, anchor.x * scale - viewportPoint.x), maxX),
                       y: min(max(0, anchor.y * scale - viewportPoint.y), maxY))
    }

    private func animateZoom(to scale: CGFloat, keeping anchor: CGPoint, from start: CGPoint, to end: CGPoint) {
        cancelZoomAnimation()
        // 停掉还在惯性滑动的列表，否则它会和动画抢偏移。
        collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        isZooming = true
        zoomAnimation = ZoomAnimation(fromScale: layout.zoomScale, toScale: scale, anchor: anchor, fromPoint: start, toPoint: end)
        let link = CADisplayLink(target: FixedPageDisplayLinkProxy(self), selector: #selector(FixedPageDisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        zoomAnimationLink = link
    }

    /// 双击缩放的一帧。每一帧布局都在变，UIView 动画插值不了，所以自己驱动。
    private func stepZoomAnimation(_ link: CADisplayLink) {
        guard var animation = zoomAnimation else {
            cancelZoomAnimation()
            return
        }
        let startTime = animation.startTime ?? link.timestamp
        animation.startTime = startTime
        zoomAnimation = animation
        let progress = min(1, (link.targetTimestamp - startTime) / Self.zoomAnimationDuration)
        let eased = progress * progress * (3 - 2 * progress)
        let scale = animation.fromScale + (animation.toScale - animation.fromScale) * eased
        let pointX = animation.fromPoint.x + (animation.toPoint.x - animation.fromPoint.x) * eased
        let pointY = animation.fromPoint.y + (animation.toPoint.y - animation.fromPoint.y) * eased
        applyZoom(scale, keeping: animation.anchor, at: CGPoint(x: pointX, y: pointY))
        if progress >= 1 {
            cancelZoomAnimation()
            zoomDidSettle()
        }
    }

    private func cancelZoomAnimation() {
        zoomAnimationLink?.invalidate()
        zoomAnimationLink = nil
        zoomAnimation = nil
        isZooming = false
    }

    /// 页码跟上缩放后的位置。
    private func zoomDidSettle() {
        isZooming = false
        scrollViewDidScroll(collectionView)
    }

    // MARK: Data source

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        pages.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let dequeued = collectionView.dequeueReusableCell(withReuseIdentifier: FixedPageWebtoonCell.reuseID, for: indexPath)
        guard let cell = dequeued as? FixedPageWebtoonCell, pages.indices.contains(indexPath.item) else { return dequeued }
        cell.configure(page: pages[indexPath.item], index: indexPath.item, targetWidth: targetWidth.value,
                       cropBorders: configuration.cropBorders, isLiveTextEnabled: configuration.isLiveTextEnabled) { [weak self] index, page, ratio in
            self?.pageImageDidLoad(index: index, page: page, ratio: ratio)
        }
        cell.setShowsLiveTextButton(showsLiveTextButton)
        return cell
    }

    /// 一页的图片到了：按图片高宽比设置这一项的高度。同样的高度不重新排版。
    func pageImageDidLoad(index: Int, page: FixedPage, ratio: CGFloat) {
        guard pages.indices.contains(index), pages[index] == page, layout.setRatio(ratio, forItem: index) else { return }
        layout.invalidateLayout()
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let cell = cell as? FixedPageWebtoonCell else { return }
        cell.pageMoved(to: indexPath.item)
        cell.load()
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? FixedPageWebtoonCell)?.unload()
    }

    // MARK: Scroll → progress

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        container?.readerHideControlsForPageTurn()
        isFingerScrolling = true
        if isAutoScrolling { isPausedByTouch = true }
        // 拖动接管还在进行的双击缩放。
        if zoomAnimation != nil {
            cancelZoomAnimation()
            zoomDidSettle()
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { isFingerScrolling = false }
        if isAutoScrolling, !decelerate { isPausedByTouch = false }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        isFingerScrolling = false
        if isAutoScrolling { isPausedByTouch = false }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // 缩放时每一帧都在改偏移；停下后再算。
        guard !isZooming else { return }
        let midY = scrollView.contentOffset.y + scrollView.bounds.height / 2
        // 页面那一列在内容中间，放大后可能已经拖离屏幕中间。
        let columnX = scrollView.contentSize.width / 2
        if let indexPath = collectionView.indexPathForItem(at: CGPoint(x: columnX, y: midY)), indexPath.item != currentIndex {
            currentIndex = indexPath.item
            container?.reader(didMoveToPage: currentIndex, total: pages.count)
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: view)
        let third = view.bounds.height / 3
        let action: FixedPageTapAction
        if let custom = FixedPageGlobalSettings.customTapZoneActions(isRTL: false),
           let zone = FixedPageTapZones.zoneIndex(x: Double(point.x), y: Double(point.y),
                                                  width: Double(view.bounds.width), height: Double(view.bounds.height)) {
            // 自定义点击区域：「上一页 / 下一页」在条漫里是往上 / 往下滚一屏。
            action = FixedPageTapAction(code: custom[zone])
        } else if point.y < third {
            action = .previousPage
        } else if point.y > 2 * third {
            action = .nextPage
        } else {
            action = .toggleMenu
        }
        // 菜单开着时，翻页的点按只收起菜单。
        if action.turnsPage, container?.readerHideControlsForPageTurn() == true { return }
        switch action {
        case .none: break
        case .toggleMenu: container?.readerToggleControls()
        case .previousPage: scrollByScreen(forward: false)
        case .nextPage: scrollByScreen(forward: true)
        case .previousChapter: container?.readerRequestsPreviousChapter()
        case .nextChapter: container?.readerRequestsNextChapter()
        case .bookmark: container?.readerToggleBookmark()
        case .tableOfContents: container?.readerShowTableOfContents()
        }
    }

    /// 往下（或往上）滚一屏的 85%，放大后保持左右位置。
    private func scrollByScreen(forward: Bool) {
        let distance = view.bounds.height * 0.85
        let x = collectionView.contentOffset.x
        if forward {
            let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
            collectionView.setContentOffset(CGPoint(x: x, y: min(maxY, collectionView.contentOffset.y + distance)), animated: true)
        } else {
            let target = max(-collectionView.adjustedContentInset.top, collectionView.contentOffset.y - distance)
            collectionView.setContentOffset(CGPoint(x: x, y: target), animated: true)
        }
    }
}

/// CADisplayLink 强引用它的 target；经过这个弱引用中转，阅读器关掉时不会被显示链接留住。
@MainActor
private final class FixedPageDisplayLinkProxy: NSObject {
    private weak var owner: FixedPageWebtoonViewController?

    init(_ owner: FixedPageWebtoonViewController) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.displayLinkTicked(link)
    }
}

// MARK: - Webtoon page cell
//
// 满宽的图片单元格：显示时才加载（`load()`），离开时放掉图片（省内存），图片到了把真实高宽比报给布局，支持原文字识别。

final class FixedPageWebtoonCell: UICollectionViewCell {
    static let reuseID = "FixedPageWebtoonCell"

    let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var loadTask: Task<Void, Never>?
    private var liveText: FixedPageLiveText?

    private var page: FixedPage?
    private var index = 0
    private var targetWidth: CGFloat = 0
    private var cropBorders = false
    private var isLiveTextEnabled = false
    private var loadedDisplayScale: CGFloat = 0
    /// 图片加载好后报告高宽比，带上项的序号和这张图属于哪一页。
    private var onRatio: ((Int, FixedPage, CGFloat) -> Void)?
    private var showsLiveTextButton = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        // 一页不会画到相邻的页上。
        contentView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(imageView)
        spinner.color = .white
        spinner.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(spinner)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            spinner.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // PDF 页按当时的屏幕倍数画，换了倍数要重画。
        guard page?.renderSource.isRasterizedOnDemand == true, loadedDisplayScale > 0,
              traitCollection.displayScale > 0, traitCollection.displayScale != loadedDisplayScale else { return }
        load()
    }

    func configure(page: FixedPage, index: Int, targetWidth: CGFloat, cropBorders: Bool, isLiveTextEnabled: Bool,
                   onRatio: @escaping (Int, FixedPage, CGFloat) -> Void) {
        self.page = page
        self.index = index
        self.targetWidth = targetWidth
        self.cropBorders = cropBorders
        self.isLiveTextEnabled = isLiveTextEnabled
        self.onRatio = onRatio
        if isLiveTextEnabled, liveText == nil {
            imageView.isUserInteractionEnabled = true
            liveText = FixedPageLiveText(imageView: imageView)
            liveText?.setShowsButton(showsLiveTextButton)
        }
    }

    func load() {
        guard let page else { return }
        loadTask?.cancel()
        let renderScale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
        loadedDisplayScale = renderScale
        let width = targetWidth
        let crop = cropBorders
        // 已经在内存里的页面在这次布局就显示，不先露出一帧黑底。
        if let image = FixedPageImageLoader.cachedImage(for: page, targetWidth: width, renderScale: renderScale, cropBorders: crop) {
            spinner.stopAnimating()
            show(image, of: page)
            return
        }
        spinner.startAnimating()
        loadTask = Task { [weak self] in
            let image = await FixedPageImageLoader.loadImage(for: page, targetWidth: width, renderScale: renderScale, cropBorders: crop)
            guard let self, !Task.isCancelled else { return }
            self.spinner.stopAnimating()
            guard let image else { return }
            self.show(image, of: page)
        }
    }

    private func show(_ image: UIImage, of page: FixedPage) {
        guard image.size.width > 0 else { return }
        imageView.image = image
        onRatio?(index, page, image.size.height / image.size.width)
        if isLiveTextEnabled { liveText?.analyze(image) }
    }

    /// 这个单元格的页现在是第 `index` 项。
    func pageMoved(to index: Int) {
        self.index = index
    }

    func setShowsLiveTextButton(_ shows: Bool) {
        guard shows != showsLiveTextButton else { return }
        showsLiveTextButton = shows
        liveText?.setShowsButton(shows)
    }

    func unload() {
        loadTask?.cancel()
        liveText?.clear()
        imageView.image = nil
        spinner.stopAnimating()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        unload()
    }
}

// MARK: - Webtoon layout
//
// 竖向、满宽、高度不定的布局（改自 Aidoku 的 VerticalContentOffsetPreservingLayout）。
// 图片加载后高度变化时，屏幕上正在看的那一页位置不动；宽屏可以限制宽度（左右留黑边）。

final class FixedPageWebtoonLayout: UICollectionViewFlowLayout {
    private let defaultRatio: CGFloat = 1.435
    /// 每项图片测得的高宽比。
    private var ratios: [Int: CGFloat] = [:]
    private var currentAttributes: [IndexPath: UICollectionViewLayoutAttributes] = [:]
    private var computedContentSize: CGSize = .zero
    private let configuration: FixedPageReaderConfiguration
    /// 上次排版时的缩放；缩放变化的那次排版由缩放代码自己定位偏移。
    private var preparedZoomScale: CGFloat = 1

    /// 双指、双击缩放：每页和页间距都乘这个倍数，内容两个方向都变大，放大后原生地左右滚动。
    var zoomScale: CGFloat = 1

    init(configuration: FixedPageReaderConfiguration) {
        self.configuration = configuration
        super.init()
        scrollDirection = .vertical
        minimumInteritemSpacing = 0
        minimumLineSpacing = configuration.pageSpacing
        sectionInset = .zero
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 全部页面都换了：忘掉测得的高度和上次的位置。
    func clearRatios() {
        ratios = [:]
        currentAttributes = [:]
    }

    /// 这一项的高度变了没有（变了才需要重新排版）。
    @discardableResult
    func setRatio(_ ratio: CGFloat, forItem index: Int) -> Bool {
        guard ratio > 0, ratios[index] != ratio else { return false }
        ratios[index] = ratio
        return true
    }

    private func height(for index: Int, width: CGFloat) -> CGFloat {
        width * (ratios[index] ?? defaultRatio)
    }

    /// 重新排版时视线停留的那一项，以及它的上边离视口顶部多远：第一个上边在顶部或以下的项，
    /// 或者盖住整个视口的那一项。它上面的项（刚加载好、高度变了）往上长，不会把正在看的内容往下推。
    private struct ScrollAnchor {
        let item: Int
        let distanceFromTop: CGFloat
    }

    private func scrollAnchor(in collectionView: UICollectionView) -> ScrollAnchor? {
        guard !currentAttributes.isEmpty else { return nil }
        let top = collectionView.contentOffset.y
        let bottom = top + collectionView.bounds.height
        var startingBelowTop: UICollectionViewLayoutAttributes?
        var coveringTop: UICollectionViewLayoutAttributes?
        for attributes in currentAttributes.values {
            let frame = attributes.frame
            if frame.minY >= top, frame.minY < bottom {
                if startingBelowTop.map({ frame.minY < $0.frame.minY }) ?? true { startingBelowTop = attributes }
            } else if frame.minY < top, frame.maxY > top {
                coveringTop = attributes
            }
        }
        guard let anchor = startingBelowTop ?? coveringTop else { return nil }
        return ScrollAnchor(item: anchor.indexPath.item, distanceFromTop: anchor.frame.minY - top)
    }

    override var collectionViewContentSize: CGSize { computedContentSize }

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        layOut(collectionView)
    }

    private func layOut(_ collectionView: UICollectionView) {
        let scale = zoomScale
        let anchor = scale == preparedZoomScale ? scrollAnchor(in: collectionView) : nil
        preparedZoomScale = scale
        currentAttributes = [:]

        let totalWidth = collectionView.bounds.width
        let effectiveWidth = configuration.pillarbox
            ? min(totalWidth, max(200, totalWidth * configuration.pillarboxAmount))
            : totalWidth
        let originX = (totalWidth - effectiveWidth) / 2

        // 每条边都对齐到屏幕像素：两页在半个像素处相接会各自抗锯齿，中间透出一条细黑线。
        let pixelScale = max(1, collectionView.traitCollection.displayScale)
        func pixelAligned(_ value: CGFloat) -> CGFloat {
            (value * pixelScale).rounded() / pixelScale
        }
        let minX = pixelAligned(originX * scale)
        let maxX = pixelAligned((originX + effectiveWidth) * scale)

        var originY: CGFloat = 0
        var lastMaxY: CGFloat = 0
        let count = collectionView.numberOfItems(inSection: 0)
        for item in 0..<count {
            let indexPath = IndexPath(item: item, section: 0)
            let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
            let itemHeight = height(for: item, width: effectiveWidth)
            let minY = pixelAligned(originY * scale)
            let maxY = pixelAligned((originY + itemHeight) * scale)
            attributes.frame = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            currentAttributes[indexPath] = attributes
            lastMaxY = maxY
            originY += itemHeight + minimumLineSpacing
        }
        computedContentSize = CGSize(width: totalWidth * scale, height: lastMaxY)

        // 视线停留的那一项保持在屏幕上原来的位置。
        if let anchor, let frame = currentAttributes[IndexPath(item: anchor.item, section: 0)]?.frame {
            let maxOffset = max(0, computedContentSize.height - collectionView.bounds.height)
            let y = min(max(0, frame.minY - anchor.distanceFromTop), maxOffset)
            if abs(y - collectionView.contentOffset.y) > 0.5 {
                UIView.performWithoutAnimation {
                    collectionView.contentOffset.y = y
                }
            }
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        currentAttributes[indexPath]
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        currentAttributes.values.filter { rect.intersects($0.frame) }
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != collectionView?.bounds.width
    }
}

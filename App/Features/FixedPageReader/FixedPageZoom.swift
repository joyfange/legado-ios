// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Features/FixedPageReader/FixedPageZoom.swift, FixedPageZoomableScrollView.swift,
// FixedPageReaderControlTapDelegate.swift and FixedPageModeReader.swift; adapted for 墨卷 (Legado iOS):
// Live Text (VisionKit, iOS 16+) behind an availability check. See THIRD_PARTY_NOTICES.md.

import UIKit
@preconcurrency import VisionKit

// MARK: - Reader protocols
//
// 容器（`FixedPageReaderViewController`）通过 `FixedPageModeReader` 驱动一种模式阅读器（翻页 / 条漫），
// 模式阅读器通过 `FixedPageReaderContainer` 回调。

@MainActor
protocol FixedPageModeReader: UIViewController {
    var container: FixedPageReaderContainer? { get set }
    /// 换上这些页面，跳到 `startPage`。
    func setPages(_ pages: [FixedPage], startPage: Int)
    /// 屏幕上那一页的页码。
    func currentPageIndex() -> Int
    func goToPage(_ index: Int, animated: Bool)
    /// 阅读器菜单出现或消失了。每页的「原文字识别」按钮跟着它（`FixedPageZoom.showsLiveTextButton`）。
    func setControlsShown(_ shown: Bool)
    /// 条漫模式的自动滚动。
    func stopAutoScroll()
    func toggleAutoScroll()
    var isAutoScrolling: Bool { get }
    /// 改速度，不重建阅读器。
    func setAutoScrollSpeed(_ speed: Int)
}

extension FixedPageModeReader {
    func stopAutoScroll() {}
    func toggleAutoScroll() {}
    var isAutoScrolling: Bool { false }
    func setAutoScrollSpeed(_ speed: Int) {}
}

@MainActor
protocol FixedPageReaderContainer: AnyObject {
    /// 屏幕上的页变了。
    func reader(didMoveToPage page: Int, total: Int)
    func readerRequestsNextChapter()
    func readerRequestsPreviousChapter()
    func readerAutoScrollStateChanged(_ isActive: Bool)
    /// 页面开始或停止移动（手指、惯性、自动滚动）。
    func readerContentScrollingChanged(_ isScrolling: Bool)
    /// 滑动、拖动或翻页的点按：菜单收起。菜单原来是开着的时返回 true，这次点按就只收起菜单，不翻页。
    @discardableResult
    func readerHideControlsForPageTurn() -> Bool
    func readerToggleControls()
    func readerShowTableOfContents()
    /// 自定义点击区域里的「添加 / 取消书签」。
    func readerToggleBookmark()
}

// MARK: - Zoom pieces shared by both layouts
//
// 两种布局都能双指缩放、双击放大。阅读器的单击（翻页、呼出菜单）要等双击失败才生效，
// 否则双击的第一下会先翻页；设置里关掉双击放大后，单击不用再等。

enum FixedPageZoom {
    /// 最大放大倍数（相对适配大小）。
    static let maximumScale: CGFloat = 5
    /// 双击放大到的倍数。
    static let doubleTapScale: CGFloat = 2

    /// 放大了（回弹或取整留下的一点点不算）。
    static func isZoomedIn(_ scale: CGFloat) -> Bool {
        scale > 1.01
    }

    /// 原文字识别的按钮跟着阅读器菜单出现、消失；放大时也收起，不挡住正在看的内容。
    static func showsLiveTextButton(controlsShown: Bool, zoomScale: CGFloat) -> Bool {
        controlsShown && !isZoomedIn(zoomScale)
    }
}

/// 阅读器的点按区域不吃掉页面里控件（比如原文字识别按钮、重试按钮）上的点按。
@MainActor
final class FixedPageReaderControlTapDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        Self.acceptsReaderTap(on: touch.view)
    }

    /// 单击等双击放大失败后才生效。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer is FixedPageDoubleTapZoomGestureRecognizer
    }

    static func acceptsReaderTap(on view: UIView?) -> Bool {
        var candidate = view
        while let current = candidate {
            if current is UIControl { return false }
            candidate = current.superview
        }
        return true
    }
}

/// 双击放大。单独一个类型，单击只等它。
final class FixedPageDoubleTapZoomGestureRecognizer: UITapGestureRecognizer {
    private let gate = FixedPageDoubleTapZoomGate()

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        numberOfTapsRequired = 2
        delegate = gate
    }
}

/// 双击放大关掉时它收不到任何触摸，单击就不用等它（已经打开的阅读器里也立即生效）。
@MainActor
final class FixedPageDoubleTapZoomGate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        FixedPageGlobalSettings.doubleTapToZoom && FixedPageReaderControlTapDelegate.acceptsReaderTap(on: touch.view)
    }
}

// MARK: - Live Text

/// 图片上的「原文字识别」（VisionKit，iOS 16 起）：选取、复制、查询图片里的文字。iOS 15 上不做任何事。
@MainActor
final class FixedPageLiveText {
    private weak var imageView: UIImageView?
    private var interaction: AnyObject?
    private var task: Task<Void, Never>?
    private var showsButton = false

    init(imageView: UIImageView) {
        self.imageView = imageView
        if #available(iOS 16.0, *), ImageAnalyzer.isSupported {
            let interaction = ImageAnalysisInteraction()
            interaction.preferredInteractionTypes = .automatic
            interaction.isSupplementaryInterfaceHidden = true
            imageView.addInteraction(interaction)
            self.interaction = interaction
        }
    }

    /// 分析这张图里的文字（后台），分析好后按当前状态显示按钮。
    func analyze(_ image: UIImage) {
        task?.cancel()
        guard #available(iOS 16.0, *), ImageAnalyzer.isSupported, interaction != nil else { return }
        task = Task { @MainActor [weak self] in
            let analyzer = ImageAnalyzer()
            let configuration = ImageAnalyzer.Configuration([.text])
            guard let analysis = try? await analyzer.analyze(image, configuration: configuration),
                  !Task.isCancelled, let self,
                  let interaction = self.interaction as? ImageAnalysisInteraction else { return }
            interaction.analysis = analysis
            self.applyButtonVisibility(animated: false)
        }
    }

    func setShowsButton(_ shows: Bool) {
        guard shows != showsButton else { return }
        showsButton = shows
        applyButtonVisibility(animated: true)
    }

    /// 换图片前清掉：否则复用的单元格会在下一页上选出上一页的文字。
    func clear() {
        task?.cancel()
        task = nil
        if #available(iOS 16.0, *), let interaction = interaction as? ImageAnalysisInteraction {
            interaction.analysis = nil
        }
    }

    private func applyButtonVisibility(animated: Bool) {
        guard #available(iOS 16.0, *), let interaction = interaction as? ImageAnalysisInteraction else { return }
        // 正在选取文字时按钮是退出选取的办法，留着。
        guard !interaction.selectableItemsHighlighted else { return }
        interaction.setSupplementaryInterfaceHidden(!showsButton, animated: animated)
    }
}

// MARK: - Zoom container

/// 翻页模式里一个跨页（`FixedPageSpreadViewController`）唯一的缩放层：双指在适配大小和 `maximumScale` 之间缩放，
/// 双击放大到 2 倍再双击还原，内容比屏幕小时居中。翻页仍由外面的翻页控制器负责。
final class FixedPageZoomableScrollView: UIScrollView, UIScrollViewDelegate {
    /// 被缩放的视图。
    var zoomView: UIView? {
        didSet { replaceZoomView(oldValue) }
    }

    /// 关闭：不能双指、不能双击、不能拖动。
    var zoomEnabled = true {
        didSet { applyZoomEnabled() }
    }

    /// 双指或双击缩放停在这个倍数。PDF 页按它重画，文字保持清楚。
    var onZoomSettled: ((CGFloat) -> Void)?

    /// 倍数变了（缩放的每一帧）。
    var onZoomScaleChanged: ((CGFloat) -> Void)?

    private lazy var doubleTap = FixedPageDoubleTapZoomGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        insetsLayoutMarginsFromSafeArea = false
        scrollsToTop = false
        addGestureRecognizer(doubleTap)
        applyZoomEnabled()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        centerContent()
    }

    func resetZoom() {
        setZoomScale(minimumZoomScale, animated: false)
    }

    /// 双击要放大到的区域（缩放视图坐标）：适配大小时以点按处为中心放大 2 倍；已经放大时还原。
    static func doubleTapTarget(tappedAt point: CGPoint, currentScale: CGFloat, minimumScale: CGFloat, viewportSize: CGSize) -> CGRect {
        let scale = currentScale > minimumScale + 0.01 ? minimumScale : FixedPageZoom.doubleTapScale
        let size = CGSize(width: viewportSize.width / scale, height: viewportSize.height / scale)
        return CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
    }

    private func applyZoomEnabled() {
        if !zoomEnabled { resetZoom() }
        maximumZoomScale = zoomEnabled ? FixedPageZoom.maximumScale : minimumZoomScale
        isScrollEnabled = zoomEnabled
        doubleTap.isEnabled = zoomEnabled
    }

    private func replaceZoomView(_ previous: UIView?) {
        guard previous !== zoomView else { return }
        if previous?.superview === self { previous?.removeFromSuperview() }
        if let zoomView, zoomView.superview !== self { addSubview(zoomView) }
    }

    /// 内容比屏幕小（缩小到适配大小以下、回弹之前）时放在中间。
    private func centerContent() {
        let horizontal = max(0, (bounds.width - contentSize.width) / 2)
        let vertical = max(0, (bounds.height - contentSize.height) / 2)
        let inset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if contentInset != inset { contentInset = inset }
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard let zoomView else { return }
        let target = Self.doubleTapTarget(tappedAt: recognizer.location(in: zoomView), currentScale: zoomScale,
                                          minimumScale: minimumZoomScale, viewportSize: bounds.size)
        zoom(to: target, animated: true)
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        zoomView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        onZoomScaleChanged?(zoomScale)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        onZoomSettled?(scale)
    }
}

import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

struct ReaderInteractivePopEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.enableInteractivePopIfAvailable()
    }

    static func dismantleUIViewController(_ uiViewController: Controller, coordinator: Void) {
        uiViewController.restoreInteractivePopDelegate()
    }

    final class Controller: UIViewController {
        private weak var popGesture: UIGestureRecognizer?
        private var previousDelegate: (any UIGestureRecognizerDelegate)?
        private var releasedDelegate = false

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enableInteractivePopIfAvailable()
        }

        func enableInteractivePopIfAvailable() {
            guard let navigationController,
                  navigationController.viewControllers.count > 1,
                  let gesture = navigationController.interactivePopGestureRecognizer else { return }
            if gesture.delegate != nil {
                previousDelegate = gesture.delegate
                gesture.delegate = nil
                releasedDelegate = true
            }
            gesture.isEnabled = true
            popGesture = gesture
        }

        func restoreInteractivePopDelegate() {
            guard releasedDelegate, let popGesture, popGesture.delegate == nil else { return }
            popGesture.delegate = previousDelegate
            previousDelegate = nil
            releasedDelegate = false
        }

    }
}

struct ReaderMenuDismissShape: Shape {
    var leadingExclusion: CGFloat = 24

    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: min(max(leadingExclusion, 0), rect.width),
            y: 0,
            width: max(rect.width - leadingExclusion, 0),
            height: rect.height
        ))
    }
}

@MainActor enum ReaderScreenOrientation {
    static private(set) var supportedOrientations: UIInterfaceOrientationMask = .allButUpsideDown

    static func apply(_ value: String) {
        let mask: UIInterfaceOrientationMask = switch value {
        case "1": .portrait
        case "2": .landscape
        case "3": .all
        case "4": .portraitUpsideDown
        case "5": .landscapeLeft
        default: .allButUpsideDown
        }
        supportedOrientations = safeMask(mask)
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        if #available(iOS 16.0, *) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: supportedOrientations), errorHandler: ReaderScreenOrientation.ignoreGeometryError)
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    static func restoreApplicationDefault() { apply("0") }

    /// 系统可能在后台线程回调失败结果：不能是主线程隔离的闭包（Swift 6 会在回调时检查线程直接闪退）。
    nonisolated static let ignoreGeometryError: @Sendable (Error) -> Void = { _ in }

    /// iPhone（尤其全面屏机型）不支持倒置竖屏：只返回 .portraitUpsideDown 时系统找不到共同方向，
    /// 会抛 UIApplicationInvalidInterfaceOrientation 直接闪退（每次打开书都会触发）。手机上改成竖向。
    static func safeMask(_ mask: UIInterfaceOrientationMask) -> UIInterfaceOrientationMask {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return mask }
        let usable = mask.intersection(.allButUpsideDown)
        return usable.isEmpty ? .portrait : usable
    }
}

/// Scrolls a table of contents to the chapter being read. The delay lets a
/// freshly presented List build its rows before scrolling.
enum ReaderTOCLocator {
    @MainActor
    static func scroll<ID: Hashable>(_ proxy: ScrollViewProxy, to id: ID?, animated: Bool = false) {
        guard let id else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + (animated ? 0 : 0.2)) {
            if animated {
                withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
            } else {
                proxy.scrollTo(id, anchor: .center)
            }
        }
    }
}

// MARK: - 左边缘右滑合上书

/// 左边缘右滑关闭阅读页的判定（仿 Yuedu-reader 的边缘手势思路，自行实现）：只认从屏幕左边约 20pt 内开始、
/// 以水平向右为主的拖动；松手时拖过约四分之一屏宽，或向右甩得够快才合上，否则弹回。
enum ReaderEdgeSwipePolicy {
    /// 手指按下的位置离左边多近才算边缘手势（再往里的拖动留给翻页）。
    static let edgeWidth: CGFloat = 22
    static let closeFraction: CGFloat = 0.25
    static let closeVelocity: CGFloat = 650

    static func startsAtEdge(initialX: CGFloat) -> Bool { initialX >= 0 && initialX <= edgeWidth }

    static func shouldBegin(initialX: CGFloat, translation: CGPoint) -> Bool {
        guard startsAtEdge(initialX: initialX) else { return false }
        if translation == .zero { return true }
        return translation.x > 0 && translation.x >= abs(translation.y)
    }

    static func progress(translationX: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        return min(max(translationX / width, 0), 1)
    }

    /// 松手：快速右甩一定合上、快速左甩一定弹回，否则看拖了多远。
    static func shouldClose(progress: CGFloat, velocityX: CGFloat) -> Bool {
        if velocityX >= closeVelocity { return true }
        if velocityX <= -closeVelocity { return false }
        return progress >= closeFraction
    }

    /// 拖动中整页的样子：跟着手指往右移（比手指慢一半）、缩小到约 88%、四角变圆。
    static func cardTransform(progress: CGFloat, translationX: CGFloat) -> (scale: CGFloat, offsetX: CGFloat, cornerRadius: CGFloat) {
        let p = min(max(progress, 0), 1)
        return (1 - 0.12 * p, max(translationX, 0) * 0.5, 40 * min(p * 5, 1))
    }
}

/// 书架上每本书封面的位置（窗口坐标）：合上书时整页缩回到这本书的封面上。
@MainActor enum ReaderCloseTargets {
    private static var frames: [String: CGRect] = [:]

    static func record(_ frame: CGRect, for bookURL: String) {
        guard !bookURL.isEmpty, frame.width > 1, frame.height > 1 else { return }
        if frames.count > 400 { frames.removeAll() }
        frames[bookURL] = frame
    }

    static func frame(for bookURL: String, in bounds: CGRect) -> CGRect? {
        guard let frame = frames[bookURL], bounds.intersects(frame) else { return nil }
        return frame
    }
}

extension View {
    /// 记下这本书封面在屏幕上的位置（书架封面用），供阅读页左边缘右滑合上书时缩回去。
    func readerCloseTarget(_ bookURL: String) -> some View {
        background(GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            Color.clear
                .onAppear { ReaderCloseTargets.record(frame, for: bookURL) }
                .onChange(of: frame) { ReaderCloseTargets.record($0, for: bookURL) }
        })
    }
}

/// 只在屏幕左边缘开始的拖动：它没失败之前，其他拖动手势（翻页的拖动、滚动）都等它——
/// 从边缘起手的拖动归它，离边缘远的按下它立刻失败，翻页不受影响。轻点不受影响。
final class ReaderEdgeDismissPanGestureRecognizer: UIScreenEdgePanGestureRecognizer {
    private(set) var initialLocation: CGPoint = .zero

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first, let view { initialLocation = touch.location(in: view) }
        super.touchesBegan(touches, with: event)
    }

    override func reset() {
        super.reset()
        initialLocation = .zero
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func shouldBeRequiredToFail(by otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if otherGestureRecognizer is UIPanGestureRecognizer { return true }
        return super.shouldBeRequiredToFail(by: otherGestureRecognizer)
    }
}

/// 当前整页打开的阅读页的「合上书」控制器：返回按钮、上滑退出用它播放和边缘手势同样的合书动画。
@MainActor enum ReaderBookCloser {
    static weak var active: ReaderEdgeSwipeDismiss.Controller?

    /// 播放合上书的动画并关掉阅读页；返回 false 表示合不了，调用方自己关。
    static func close() -> Bool { active?.closeBook() ?? false }
}

/// 阅读页整页打开（书架、继续阅读、全局播放条都是全屏盖上来）时：从屏幕左边缘向右滑合上书。
/// 拖动时整页跟着手指缩小、变圆角，后面露出书架；松手合上时这一页缩回书架上这本书的封面（像合上书一样
/// 绕左边书脊转过去并淡出），不够远就弹回。被推入导航栈的阅读页不装它（那里是系统的边缘返回）。
struct ReaderEdgeSwipeDismiss: UIViewControllerRepresentable {
    var isEnabled: Bool
    var bookURL: String
    /// 能不能直接合上；返回 false 时阅读页自己处理（例如先问要不要加入书架），这一页弹回。
    var canClose: () -> Bool
    /// 不带动画地关掉阅读页（动画已经由手势做完）。
    var close: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.isEnabled = isEnabled
        controller.bookURL = bookURL
        controller.canClose = canClose
        controller.close = close
        controller.installIfPossible()
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: Void) {
        controller.uninstall()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var isEnabled = true
        var bookURL = ""
        var canClose: (() -> Bool)?
        var close: (() -> Void)?
        private var pan: ReaderEdgeDismissPanGestureRecognizer?
        private weak var host: UIViewController?
        private var dim: UIView?
        private weak var insertedPresenterView: UIView?
        private var isSettling = false

        override func loadView() {
            view = UIView(frame: .zero)
            view.isUserInteractionEnabled = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            installIfPossible()
        }

        /// 整页呈现的那一层（最外层的父控制器）；被推入导航栈时返回 nil。
        private func modalHost() -> UIViewController? {
            if let navigation = navigationController, navigation.viewControllers.count > 1 { return nil }
            var top: UIViewController = self
            while let parent = top.parent { top = parent }
            guard top.presentingViewController != nil,
                  top.modalPresentationStyle == .fullScreen || top.modalPresentationStyle == .overFullScreen else { return nil }
            return top
        }

        func installIfPossible() {
            guard pan == nil, view.window != nil, let host = modalHost() else { return }
            let gesture = ReaderEdgeDismissPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            gesture.edges = .left
            gesture.maximumNumberOfTouches = 1
            gesture.delegate = self
            host.view.addGestureRecognizer(gesture)
            pan = gesture
            self.host = host
            ReaderBookCloser.active = self
        }

        func uninstall() {
            if let pan { pan.view?.removeGestureRecognizer(pan) }
            pan = nil
            if ReaderBookCloser.active === self { ReaderBookCloser.active = nil }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === pan, let pan, let hostView = host?.view, isEnabled, !isSettling,
                  host?.presentedViewController == nil else { return false }
            return ReaderEdgeSwipePolicy.shouldBegin(initialX: pan.initialLocation.x, translation: pan.translation(in: hostView))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        @objc private func handlePan(_ gesture: ReaderEdgeDismissPanGestureRecognizer) {
            guard let host, let hostView = host.view else { return }
            let translation = gesture.translation(in: hostView.superview ?? hostView)
            let width = hostView.bounds.width
            let progress = ReaderEdgeSwipePolicy.progress(translationX: translation.x, width: width)
            switch gesture.state {
            case .began:
                beginInteraction(host: host)
                apply(progress: progress, translationX: translation.x)
            case .changed:
                apply(progress: progress, translationX: translation.x)
            case .ended:
                let velocity = gesture.velocity(in: hostView.superview ?? hostView).x
                if ReaderEdgeSwipePolicy.shouldClose(progress: progress, velocityX: velocity), canClose?() ?? true {
                    finishClose()
                } else {
                    cancelInteraction()
                }
            case .cancelled, .failed:
                cancelInteraction()
            default:
                break
            }
        }

        /// 把书架（呈现阅读页的那一层）放回窗口里垫在下面：整页阅读页盖着时系统已经把它移出窗口了。
        private func beginInteraction(host: UIViewController) {
            guard let hostView = host.view, let window = hostView.window else { return }
            var topLevel: UIView = hostView
            while let superview = topLevel.superview, superview !== window { topLevel = superview }
            if let presenterView = host.presentingViewController?.view, presenterView.window == nil {
                presenterView.frame = window.bounds
                window.insertSubview(presenterView, belowSubview: topLevel)
                insertedPresenterView = presenterView
            }
            let dim = UIView(frame: window.bounds)
            dim.backgroundColor = UIColor.black
            dim.alpha = 0.3
            dim.isUserInteractionEnabled = false
            window.insertSubview(dim, belowSubview: topLevel)
            self.dim = dim
            hostView.layer.cornerCurve = .continuous
            hostView.layer.masksToBounds = true
        }

        private func apply(progress: CGFloat, translationX: CGFloat) {
            guard let hostView = host?.view else { return }
            let card = ReaderEdgeSwipePolicy.cardTransform(progress: progress, translationX: translationX)
            hostView.transform = CGAffineTransform(translationX: card.offsetX, y: 0).scaledBy(x: card.scale, y: card.scale)
            hostView.layer.cornerRadius = card.cornerRadius / max(card.scale, 0.01)
            dim?.alpha = 0.3 * (1 - progress)
        }

        /// UIView 动画，等它做完再接着走（完成回调里不直接改状态，和 EPUB 翻页动画同一种写法）。
        private func animate(_ duration: TimeInterval, spring: Bool, _ animations: @escaping @MainActor @Sendable () -> Void) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                if spring {
                    UIView.animate(withDuration: duration, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0,
                                   options: [.allowUserInteraction, .beginFromCurrentState],
                                   animations: animations) { _ in done.resume() }
                } else {
                    UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseInOut],
                                   animations: animations) { _ in done.resume() }
                }
            }
        }

        private func cancelInteraction() {
            guard let hostView = host?.view else { return }
            isSettling = true
            let dim = self.dim
            Task { @MainActor in
                await animate(0.42, spring: true) {
                    hostView.transform = .identity
                    hostView.layer.cornerRadius = 0
                    dim?.alpha = 0.3
                }
                hostView.layer.masksToBounds = false
                cleanUp(removePresenter: true)
                isSettling = false
            }
        }

        /// 返回按钮 / 上滑退出也走「合上书」：书架垫到下面，再播放和边缘手势松手后同一段动画。
        /// 返回 false 表示现在合不了（不是整页打开的阅读页、正在动画中），调用方按原来的方式关掉。
        @discardableResult
        func closeBook() -> Bool {
            guard isEnabled, !isSettling, let host, host.presentedViewController == nil, host.view.window != nil else { return false }
            beginInteraction(host: host)
            finishClose()
            return true
        }

        /// 合上（参考 Yuedu-reader 的开合书动画，自行实现）：
        /// 1. 书架上这本书的封面以左边书脊为轴从侧面翻过来，盖在当前这一页上（封面合上）；
        /// 2. 合好的书（封面）缩回书架上这本书的位置，和书架上的封面严丝合缝地重合。
        /// 书不在书架上（找不到封面位置）时：这一页绕书脊转过去并淡出。最后不带动画地关掉阅读页。
        private func finishClose() {
            guard let host, let hostView = host.view, let window = hostView.window,
                  let pageSnapshot = hostView.snapshotView(afterScreenUpdates: false) else {
                close?()
                return
            }
            isSettling = true
            let start = hostView.frame
            let bounds = window.bounds
            let startRadius = hostView.layer.cornerRadius * hostView.transform.a
            let dim = self.dim
            let targetFrame = ReaderCloseTargets.frame(for: bookURL, in: bounds)
            // 书架上的封面：书架已经垫在阅读页下面，直接截下封面那一块。
            var coverSnapshot: UIView?
            if let target = targetFrame, let presenterView = host.presentingViewController?.view, presenterView.window != nil {
                presenterView.layoutIfNeeded()
                let local = presenterView.convert(target, from: nil)
                coverSnapshot = presenterView.resizableSnapshotView(from: local, afterScreenUpdates: true, withCapInsets: .zero)
            }
            guard let target = targetFrame, let cover = coverSnapshot else {
                spinAway(pageSnapshot, from: start, radius: startRadius, window: window, bounds: bounds)
                return
            }

            // 整本书：一个容器，里面是这一页（书页）和盖上来的封面。
            let book = UIView(frame: start)
            book.layer.cornerCurve = .continuous
            book.layer.cornerRadius = startRadius
            book.layer.masksToBounds = false
            window.addSubview(book)
            hostView.alpha = 0

            let page = pageSnapshot
            page.frame = book.bounds
            page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            page.layer.cornerCurve = .continuous
            page.layer.cornerRadius = startRadius
            page.layer.masksToBounds = true
            book.addSubview(page)
            // 封面翻过来时书页慢慢变暗（被封面的影子罩住）。
            let shade = UIView(frame: book.bounds)
            shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            shade.backgroundColor = .black
            shade.alpha = 0
            shade.layer.cornerCurve = .continuous
            shade.layer.cornerRadius = startRadius
            shade.layer.masksToBounds = true
            book.addSubview(shade)

            let coverHolder = UIView(frame: book.bounds)
            coverHolder.layer.cornerCurve = .continuous
            coverHolder.layer.cornerRadius = startRadius
            coverHolder.layer.masksToBounds = true
            coverHolder.layer.isDoubleSided = false
            cover.frame = coverHolder.bounds
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            coverHolder.addSubview(cover)
            book.addSubview(coverHolder)
            // 封面以左边（书脊）为轴：锚点挪到左边中点，位置不变。
            coverHolder.layer.anchorPoint = CGPoint(x: 0, y: 0.5)
            coverHolder.layer.position = CGPoint(x: 0, y: book.bounds.midY)
            var perspective = CATransform3DIdentity
            perspective.m34 = -1 / 1100
            // 起点：封面立在书脊上（侧对着屏幕，看不见），往书页上合。
            let open = CATransform3DRotate(perspective, -.pi / 2 + 0.02, 0, 1, 0)
            coverHolder.layer.transform = open

            let foldDuration = 0.34
            let shrinkDuration = 0.42
            Task { @MainActor [weak host] in
                // 1. 封面合上
                await animate(foldDuration, spring: false) {
                    coverHolder.layer.transform = CATransform3DIdentity
                    shade.alpha = 0.35
                }
                // 2. 合好的书缩回书架上的封面
                let finalRadius: CGFloat = min(target.width, target.height) * 0.04
                await animate(shrinkDuration, spring: true) {
                    book.frame = target
                    book.layer.cornerRadius = finalRadius
                    page.layer.cornerRadius = finalRadius
                    shade.layer.cornerRadius = finalRadius
                    coverHolder.layer.cornerRadius = finalRadius
                    // 锚点在左边：容器变小后封面的大小、位置跟着书脊走。
                    coverHolder.bounds = CGRect(origin: .zero, size: target.size)
                    coverHolder.layer.position = CGPoint(x: 0, y: target.height / 2)
                    dim?.alpha = 0
                }
                book.removeFromSuperview()
                cleanUp(removePresenter: false)
                close?()
                await restoreIfStillOpen(host)
            }
        }

        /// 书不在书架上：这一页绕左边书脊转过去并淡出，缩到屏幕中间。
        private func spinAway(_ snapshot: UIView, from start: CGRect, radius: CGFloat, window: UIWindow, bounds: CGRect) {
            guard let hostView = host?.view else { close?(); return }
            let target = CGRect(x: bounds.midX - bounds.width * 0.14, y: bounds.midY - bounds.width * 0.2,
                                width: bounds.width * 0.28, height: bounds.width * 0.4)
            snapshot.frame = start
            snapshot.layer.cornerCurve = .continuous
            snapshot.layer.cornerRadius = radius
            snapshot.layer.masksToBounds = true
            window.addSubview(snapshot)
            hostView.alpha = 0
            snapshot.layer.anchorPoint = CGPoint(x: 0, y: 0.5)
            snapshot.layer.position = CGPoint(x: start.minX, y: start.midY)
            let duration = 0.46
            var perspective = CATransform3DIdentity
            perspective.m34 = -1 / 900
            let rotate = CAKeyframeAnimation(keyPath: "transform")
            rotate.values = [CATransform3DIdentity, CATransform3DRotate(perspective, -0.55, 0, 1, 0),
                             CATransform3DRotate(perspective, -1.05, 0, 1, 0)].map { NSValue(caTransform3D: $0) }
            rotate.keyTimes = [0, 0.55, 1]
            rotate.duration = duration
            rotate.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 1, 0]
            fade.keyTimes = [0, 0.55, 1]
            fade.duration = duration
            snapshot.layer.add(rotate, forKey: "close.rotate")
            snapshot.layer.add(fade, forKey: "close.fade")
            snapshot.layer.transform = CATransform3DRotate(perspective, -1.05, 0, 1, 0)
            snapshot.layer.opacity = 0
            let dim = self.dim
            Task { @MainActor [weak host] in
                await animate(duration, spring: false) {
                    snapshot.bounds = CGRect(origin: .zero, size: target.size)
                    snapshot.layer.position = CGPoint(x: target.minX, y: target.midY)
                    snapshot.layer.cornerRadius = 6
                    dim?.alpha = 0
                }
                snapshot.removeFromSuperview()
                cleanUp(removePresenter: false)
                close?()
                await restoreIfStillOpen(host)
            }
        }

        /// 兜底：阅读页没被关掉（极少见），把它恢复原样，不能留一张看不见的页。
        private func restoreIfStillOpen(_ host: UIViewController?) async {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let host, host.presentingViewController != nil, host.view.window != nil else { return }
            host.view.alpha = 1
            host.view.transform = .identity
            host.view.layer.cornerRadius = 0
            host.view.layer.masksToBounds = false
            isSettling = false
        }

        private func cleanUp(removePresenter: Bool) {
            dim?.removeFromSuperview()
            dim = nil
            if removePresenter, let presenterView = insertedPresenterView, host?.presentingViewController != nil {
                presenterView.removeFromSuperview()
            }
            insertedPresenterView = nil
        }
    }
}

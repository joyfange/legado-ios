import UIKit

/// 整页翻页动画（文字页、原书排版、跨章共用）。
///
/// 以前只给正文那一块做动画，页眉（章节名）、页脚（页码、时间）不动，看起来像只有中间的字在滑；
/// 仿真用的是系统 curlUp，从底边往上卷，不像真书。
/// 现在：先把整页（含页眉页脚、背景）拍成一张盖在窗口最上层，翻到新页并等它画好，再拍一张新页，
/// 用两张整页图做动画：覆盖（旧页带阴影滑走 / 新页盖上来）、滑动（两页并排移动）、
/// 仿真（系统书本卷页 UIPageViewController.pageCurl，和「图书」一样从右下角卷起、背面透出反字）。
@MainActor
enum PageTurnAnimator {
    struct Session {
        let overlay: UIView
        let root: UIView
        let old: UIView
    }

    /// 阅读页所在的整页视图：最上层弹出的页面（阅读页是全屏弹出的）。
    static func pageRoot(for view: UIView) -> UIView? {
        guard let window = view.window, var controller = window.rootViewController else { return nil }
        while let presented = controller.presentedViewController, !presented.isBeingDismissed {
            controller = presented
        }
        return controller.view
    }

    /// 拍下当前整页盖在最上面。之后可以放心地翻页，用户看到的仍是旧页。
    static func begin(from view: UIView) -> Session? {
        guard let window = view.window, let root = pageRoot(for: view),
              let old = root.snapshotView(afterScreenUpdates: false) else { return nil }
        let overlay = UIView(frame: window.bounds)
        overlay.isUserInteractionEnabled = false
        overlay.backgroundColor = .clear
        overlay.clipsToBounds = true
        old.frame = root.convert(root.bounds, to: window)
        overlay.addSubview(old)
        window.addSubview(overlay)
        return Session(overlay: overlay, root: root, old: old)
    }

    static func cancel(_ session: Session) {
        session.overlay.removeFromSuperview()
    }

    /// 新页已经翻好：等它画出来（网页要多等一会），拍下新页，播放动画，最后拿掉盖层。
    static func finish(_ session: Session, mode: Int, direction: Int, settleDelay: UInt64 = 50_000_000) async {
        try? await Task.sleep(nanoseconds: settleDelay)
        let overlay = session.overlay
        guard overlay.superview != nil,
              let new = session.root.snapshotView(afterScreenUpdates: false) else {
            overlay.removeFromSuperview()
            return
        }
        new.frame = session.old.frame
        let old = session.old
        let width = overlay.bounds.width
        switch mode {
        case 0:
            // 覆盖：往后翻，旧页带着右侧阴影向左抽走；往前翻，上一页从左边盖回来。
            if direction > 0 {
                overlay.insertSubview(new, belowSubview: old)
                addEdgeShadow(to: old)
                await animate(0.32) { old.transform = CGAffineTransform(translationX: -width, y: 0) }
            } else {
                overlay.addSubview(new)
                addEdgeShadow(to: new)
                new.transform = CGAffineTransform(translationX: -width, y: 0)
                await animate(0.32) { new.transform = .identity }
            }
        case 1:
            // 滑动：两页并排，一起移动。
            overlay.addSubview(new)
            let offset = CGFloat(direction) * width
            new.transform = CGAffineTransform(translationX: offset, y: 0)
            await animate(0.3) {
                new.transform = .identity
                old.transform = CGAffineTransform(translationX: -offset, y: 0)
            }
        case 2:
            await curl(from: old, to: new, in: overlay, direction: direction)
        default:
            break
        }
        overlay.removeFromSuperview()
    }

    private static func addEdgeShadow(to view: UIView) {
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowOpacity = 0.28
        view.layer.shadowRadius = 10
        view.layer.shadowOffset = CGSize(width: 4, height: 0)
        view.layer.shadowPath = UIBezierPath(rect: view.bounds).cgPath
    }

    private static func animate(_ duration: TimeInterval, _ changes: @escaping @MainActor @Sendable () -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .allowUserInteraction],
                           animations: changes) { _ in done.resume() }
        }
    }

    /// 仿真翻页：系统的书本卷页（与「图书」同一种），右下角卷起、背面半透出反字。
    private static func curl(from old: UIView, to new: UIView, in overlay: UIView, direction: Int) async {
        let pages = UIPageViewController(
            transitionStyle: .pageCurl,
            navigationOrientation: .horizontal,
            options: [.spineLocation: NSNumber(value: UIPageViewController.SpineLocation.min.rawValue)]
        )
        pages.isDoubleSided = false
        pages.view.frame = overlay.bounds
        pages.view.backgroundColor = .clear
        let oldPage = SnapshotPage(snapshot: old)
        let newPage = SnapshotPage(snapshot: new)
        pages.setViewControllers([oldPage], direction: .forward, animated: false)
        overlay.addSubview(pages.view)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            pages.setViewControllers([newPage], direction: direction > 0 ? .forward : .reverse, animated: true) { _ in
                done.resume()
            }
        }
        pages.view.removeFromSuperview()
    }

    private final class SnapshotPage: UIViewController {
        private let snapshot: UIView
        init(snapshot: UIView) {
            self.snapshot = snapshot
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { nil }
        override func loadView() {
            let container = UIView()
            container.backgroundColor = .clear
            container.clipsToBounds = true
            view = container
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            if snapshot.superview !== view {
                snapshot.removeFromSuperview()
                snapshot.transform = .identity
                view.addSubview(snapshot)
            }
            snapshot.frame = view.bounds
        }
    }
}

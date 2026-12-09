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

/// 书架上每本书的位置（窗口坐标）：打开书时从这里展开，合上书时缩回这里。
/// 同一本书可能同时出现在好几处（仿真书架的书脊、网格 / 列表封面、文件夹面板、长按面板……），
/// 每一处分开记，并记它现在是否还在界面上：之前只按书记一个位置，谁最后更新就用谁，
/// 仿真书架上的书脊根本没记，用的是切换模式前网格封面的旧位置或长按面板里的封面——
/// 开合时封面在别的地方冒出来、又突然消失，就是这个原因。
@MainActor enum ReaderCloseTargets {
    enum Kind: Int { case cover = 1, spine = 2 }

    private struct Entry {
        var frame: CGRect
        var visible: Bool
    }

    private static var entries: [String: [Int: Entry]] = [:]
    /// 这本书打开时用的是哪一处：合上时回到同一处（取它最新的位置）。
    private static var opened: [String: Int] = [:]

    static func record(_ frame: CGRect, for bookURL: String, kind: Kind) {
        guard !bookURL.isEmpty, frame.width > 1, frame.height > 1 else { return }
        if entries.count > 400 { entries.removeAll() }
        entries[bookURL, default: [:]][kind.rawValue] = Entry(frame: frame, visible: true)
    }

    /// 书架切了标签（书从「想读」归到「正在读」）：旧标签里的位置作废，等新标签里的封面 / 书脊重新登记，
    /// 合书不再缩回那个已经没有书的旧位置（缩到空处再凭空消失）。
    static func forget(_ bookURL: String) {
        entries[bookURL] = nil
    }

    static func setVisible(_ visible: Bool, for bookURL: String, kind: Kind) {
        entries[bookURL]?[kind.rawValue]?.visible = visible
    }

    /// 打开书：从现在界面上看得见的几处里挑（书脊优先，其次封面），并记下用的是哪一处。
    static func openFrame(for bookURL: String, in bounds: CGRect) -> CGRect? {
        guard let list = entries[bookURL] else { opened[bookURL] = nil; return nil }
        let best = list.filter { $0.value.visible && bounds.intersects($0.value.frame) }.max { $0.key < $1.key }
        opened[bookURL] = best?.key
        return best?.value.frame
    }

    /// 合上书：回到打开时那一处；没有记录时（从继续阅读卡片等打开）用看得见的那一处。
    static func frame(for bookURL: String, in bounds: CGRect) -> CGRect? {
        guard let list = entries[bookURL] else { return nil }
        if let kind = opened[bookURL], let entry = list[kind], bounds.intersects(entry.frame) { return entry.frame }
        return list.filter { $0.value.visible && bounds.intersects($0.value.frame) }.max { $0.key < $1.key }?.value.frame
    }

    /// 动画里那本书合上时的样子：就是书架上这一块本身（封面或书脊）。
    static func bookFrame(for spineOrCover: CGRect) -> CGRect { spineOrCover }

    /// 仿真书架上立着的书（只露出窄窄的书脊）。
    static func isSpine(_ frame: CGRect) -> Bool {
        frame.height > 0 && frame.width / frame.height < 0.5
    }
}

/// 打开书期间书架的排序冻结在打开那一刻：按「最近阅读」排序时，一打开书它的阅读时间就变了，
/// 书架在后面悄悄重排，合书时书缩回旧位置、书架再跳一下，书看着像消失了又在别处出现。
/// 合书开始时解冻（不带动画），等书架排好再取这本书的新位置。
@MainActor final class ShelfOrderFreeze: ObservableObject {
    static let shared = ShelfOrderFreeze()
    @Published private(set) var readTimes: [String: Int64]?

    /// 合书时书架要「跟上」的那本书：它打开前在「想读」，读过之后归到「正在读」，
    /// 当前书架标签里已经没有它了，书架据此切到它现在所在的标签，合书动画落到它的新位置。
    struct FollowRequest: Equatable {
        let bookURL: String
        let id = UUID()
    }
    @Published private(set) var followRequest: FollowRequest?

    func freeze(_ times: [String: Int64]) { readTimes = times }

    func thaw(following bookURL: String? = nil) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if readTimes != nil { readTimes = nil }
            if let bookURL, !bookURL.isEmpty { followRequest = FollowRequest(bookURL: bookURL) }
        }
    }
}

extension View {
    /// 记下这本书封面在屏幕上的位置（书架封面用），供打开 / 合上书的动画从这里展开、缩回这里；
    /// 开合动画进行中这张封面先藏起来（动画里的那本书就是它），落定后再显示，不会出现两本叠在一起。
    func readerCloseTarget(_ bookURL: String, kind: ReaderCloseTargets.Kind = .cover) -> some View {
        modifier(ReaderBookSourceCover(bookURL: bookURL, kind: kind))
    }
}

/// 开书动画等阅读页「第一页已经排好」的信号：开书时清零，阅读页正文（或出错、媒体页）就绪时置位。
@MainActor enum ReaderOpenSignal {
    static var ready = false
}

/// 开合书动画进行中要藏起来的书架封面。
@MainActor final class ReaderBookTransitionState: ObservableObject {
    static let shared = ReaderBookTransitionState()
    @Published var hiddenBookURL: String?
}

private struct ReaderBookSourceCover: ViewModifier {
    let bookURL: String
    let kind: ReaderCloseTargets.Kind
    @ObservedObject private var state = ReaderBookTransitionState.shared

    func body(content: Content) -> some View {
        content
            .opacity(state.hiddenBookURL == bookURL && !bookURL.isEmpty ? 0 : 1)
            .background(GeometryReader { proxy in
                let frame = proxy.frame(in: .global)
                Color.clear
                    .onAppear { ReaderCloseTargets.record(frame, for: bookURL, kind: kind) }
                    .onChange(of: frame) { ReaderCloseTargets.record($0, for: bookURL, kind: kind) }
                    .onDisappear { ReaderCloseTargets.setVisible(false, for: bookURL, kind: kind) }
            })
    }
}

// MARK: - 开书 / 合书（参考 Yuedu-reader 的 ReaderCardTransition，自行实现）

/// 开合书的数学模型：一个进度 p 决定所有画面（1 = 书完全打开、整屏；0 = 合上、在书架封面的位置）。
/// 打开是 0 → 1（smoothstep），合上是 1 → 0（ease-out cubic），同一个模型反过来，所以两边一模一样：
/// · 0.02…1.00 书从书架封面的大小长到整屏（合上时反过来缩回去）；
/// · 0.14…0.90 封面以左边书脊为轴翻开到约 108°（过了 90° 背面剔除就看不见了），翻的同时封面渐暗；
/// · 0.84…0.97 封面淡出；书页上的书脊阴影在翻到一半时最深；
/// · 0.02…0.45 圆角从封面圆角收到 0；0.04…0.72 书后面的底色淡入，盖住书架。
enum ReaderBookTransitionMath {
    static let duration: TimeInterval = 0.62
    static let maxCoverRotation: CGFloat = .pi * 0.60
    static let maxCoverShade: CGFloat = 0.38

    static func clamp(_ value: CGFloat) -> CGFloat { min(max(value, 0), 1) }

    static func phase(_ p: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
        guard hi > lo else { return p >= hi ? 1 : 0 }
        return clamp((p - lo) / (hi - lo))
    }

    static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * clamp(t) }

    static func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: lerp(a.minX, b.minX, t), y: lerp(a.minY, b.minY, t),
               width: lerp(a.width, b.width, t), height: lerp(a.height, b.height, t))
    }

    /// 打开：开始和结束都没有速度（一抬、一展开），要能看清楚封面翻开。
    static func openingProgress(_ t: CGFloat) -> CGFloat {
        let x = clamp(t)
        return x * x * (3 - 2 * x)
    }

    /// 合上：已经合上的比例，起手快、轻轻落回书架。
    static func closingFraction(_ t: CGFloat) -> CGFloat {
        let inverse = 1 - clamp(t)
        return 1 - inverse * inverse * inverse
    }

    static func frame(_ p: CGFloat, closed: CGRect, open: CGRect) -> CGRect {
        lerp(closed, open, phase(p, 0.02, 1.0))
    }

    static func cornerRadius(_ p: CGFloat, closed: CGFloat, open: CGFloat) -> CGFloat {
        lerp(closed, open, phase(p, 0.02, 0.45))
    }

    /// 封面一离开书架就开始翻（之前 0.14 才开始翻，前一小段只有封面单独放大，看着像先弹出一张封面再打开）。
    static func unfold(_ p: CGFloat) -> CGFloat { phase(p, 0.03, 0.86) }
    static func coverAngle(_ p: CGFloat) -> CGFloat { maxCoverRotation * unfold(p) }
    static func coverOpacity(_ p: CGFloat) -> CGFloat { 1 - phase(p, 0.84, 0.97) }

    static func coverShade(_ p: CGFloat) -> CGFloat {
        let u = unfold(p)
        guard u > 0 else { return 0 }
        return min(maxCoverShade * (1 - cos(maxCoverRotation * u)), maxCoverShade)
    }

    static func spineShadow(_ p: CGFloat) -> CGFloat {
        let u = unfold(p)
        guard u > 0, u < 1 else { return 0 }
        return 0.35 * sin(.pi * u)
    }

    static func shadowOpacity(_ p: CGFloat) -> CGFloat {
        // 在书架上（p = 0）没有投影：之前一开始就有一圈投影，点开时封面四周像多了一道边框。
        clamp(0.32 * phase(p, 0.02, 0.25) - 0.32 * phase(p, 0.40, 1))
    }

    static func backdropAlpha(_ p: CGFloat) -> CGFloat { phase(p, 0.04, 0.72) }
}

/// 开合书的舞台：书后的底色、书的投影、书页（纸或阅读页截图，按整屏大小缩放）、绕书脊翻的封面。
@MainActor final class ReaderBookStage {
    let root: UIView
    private let backdrop = UIView()
    private let shadowView = UIView()
    private let page: UIView
    private let pageShade = UIView()
    private let coverContainer = UIView()
    private let coverView = UIView()
    private let coverShade = CALayer()
    private let spineShadow = CAGradientLayer()
    /// 书脊开合时的「封面」：书脊淡出后露出的是这本书的封面（而不是一张白纸），封面再放大、淡入书页。
    private let faceLayer = CALayer()
    private var hasFace = false
    private let closedFrame: CGRect
    private let openFrame: CGRect
    private let closedRadius: CGFloat
    private let openRadius: CGFloat
    private let pageSize: CGSize
    private let backdropMaxAlpha: CGFloat
    /// 书架上是封面时封面绕书脊翻开；是书脊时不翻（书脊不是封面），书脊在放大的头一段淡出、露出书页，合上时反过来。
    private let flipsCover: Bool
    private var coverSnapshot: UIView?
    /// 仿真书架（书脊）：书先从书架上抽出来、转过来露出封面（这一段占进度的 0…turnEnd），
    /// 再和网格封面一样以书脊为轴翻开铺满；合上时反过来：书页缩回、封面合上盖住书页、书再转回书脊插回书架。
    /// 之前书脊是直接放大、封面半透明叠在正文上淡入淡出，合书时封面和正文叠成一团。
    private var spineMode: Bool { !flipsCover }
    static let turnEnd: CGFloat = 0.3
    /// 书转过来露出封面时的位置（书架上那本书「抽出来」的样子，比书脊高一点、稍大）。
    private var faceFrame: CGRect = .zero
    private var faceRadius: CGFloat = 0
    /// 书脊截图单独一层（不跟着封面翻），转书时变窄、最后藏起来。
    private let spineHolder = UIView()
    /// 这一段动画的时长：书脊要多一段转书，稍长。
    var preferredDuration: TimeInterval { spineMode ? 0.82 : ReaderBookTransitionMath.duration }

    /// - page: 书页（打开时是纸色的视图，合上时是阅读页截图），按 `pageSize`（整屏）大小布局后再缩放。
    /// - cover: 封面图（封面图缓存里取不到时是书架上那一块的截图）。
    init(bounds: CGRect, closedFrame: CGRect, closedRadius: CGFloat, openFrame: CGRect, openRadius: CGFloat,
         page: UIView, pageSize: CGSize, cover: UIImage?,
         backdropColor: UIColor, backdropMaxAlpha: CGFloat, flipsCover: Bool = true, coverSnapshot: UIView? = nil,
         face: UIImage? = nil) {
        root = UIView(frame: bounds)
        self.flipsCover = flipsCover
        if !flipsCover {
            let faceAspect: CGFloat = {
                guard let face, face.size.height > 0 else { return 0.7 }
                return min(max(face.size.width / face.size.height, 0.55), 0.82)
            }()
            let lift: CGFloat = 1.08
            let height = closedFrame.height * lift
            let width = height * faceAspect
            let margin: CGFloat = 10
            let centerX = min(max(closedFrame.midX, bounds.minX + width / 2 + margin), bounds.maxX - width / 2 - margin)
            let centerY = closedFrame.midY - closedFrame.height * 0.04
            faceFrame = CGRect(x: centerX - width / 2, y: centerY - height / 2, width: width, height: height)
            faceRadius = ReaderBookCoverImage.cornerRadius(for: faceFrame)
        }
        root.backgroundColor = .clear
        root.isUserInteractionEnabled = false
        self.closedFrame = closedFrame
        self.openFrame = openFrame
        self.closedRadius = closedRadius
        self.openRadius = openRadius
        self.page = page
        self.pageSize = pageSize
        self.backdropMaxAlpha = backdropMaxAlpha

        backdrop.frame = root.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.backgroundColor = backdropColor
        root.addSubview(backdrop)

        shadowView.backgroundColor = .clear
        shadowView.layer.shadowColor = UIColor.black.cgColor
        shadowView.layer.shadowRadius = 18
        shadowView.layer.shadowOffset = CGSize(width: 0, height: 10)
        root.addSubview(shadowView)

        page.transform = .identity
        page.bounds = CGRect(origin: .zero, size: pageSize)
        page.layer.cornerCurve = .continuous
        page.layer.masksToBounds = true
        root.addSubview(page)
        // 封面翻开时书页上的书脊阴影（左边一道由深到浅）。
        spineShadow.colors = [UIColor.black.withAlphaComponent(0.55).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
        spineShadow.startPoint = CGPoint(x: 0, y: 0.5)
        spineShadow.endPoint = CGPoint(x: 1, y: 0.5)
        spineShadow.opacity = 0
        pageShade.isUserInteractionEnabled = false
        pageShade.layer.addSublayer(spineShadow)
        root.addSubview(pageShade)

        // 封面不裁在书的范围里：翻开时像真的封面一样转到书外面。
        coverContainer.backgroundColor = .clear
        root.addSubview(coverContainer)
        coverView.layer.anchorPoint = CGPoint(x: 0, y: 0.5)
        coverView.layer.isDoubleSided = false
        coverView.layer.cornerCurve = .continuous
        // 封面画在图层内容上（contents + 等比填满）：图层大小逐帧变化时封面跟着缩放。
        // 之前用子视图，动画只改图层大小，子视图不会跟着变，封面整个看不见，只剩一张白纸在转。
        coverView.layer.masksToBounds = true
        let coverImage = flipsCover ? cover : face
        if let image = coverImage?.cgImage ?? coverImage.flatMap(ReaderBookCoverImage.bitmap) {
            coverView.layer.contents = image
            coverView.layer.contentsScale = coverImage?.scale ?? UIScreen.main.scale
            // 书脊模式转书时封面由窄变宽，跟着拉伸（等比填满会裁掉一大块）。
            coverView.layer.contentsGravity = flipsCover ? .resizeAspectFill : .resize
        } else {
            coverView.backgroundColor = UIColor(red: 0.14, green: 0.15, blue: 0.16, alpha: 1)
        }
        coverShade.backgroundColor = UIColor.black.cgColor
        coverShade.opacity = 0
        coverShade.isDoubleSided = false
        coverView.layer.addSublayer(coverShade)
        coverContainer.addSubview(coverView)
        // 书脊用系统截下的视图（书脊有的是 Metal 画的，画成位图会是空白，书脊就「消失」了），单独一层。
        spineHolder.isUserInteractionEnabled = false
        spineHolder.clipsToBounds = true
        root.addSubview(spineHolder)
        if let coverSnapshot, !flipsCover {
            coverSnapshot.layer.anchorPoint = .zero
            spineHolder.addSubview(coverSnapshot)
            self.coverSnapshot = coverSnapshot
        }
        // 封面已经画在 coverView 上，不再另叠一张半透明封面。
        let faceImage: CGImage? = nil
        hasFace = faceImage != nil
        if let faceImage {
            faceLayer.contents = faceImage
            faceLayer.contentsScale = face?.scale ?? UIScreen.main.scale
            faceLayer.contentsGravity = .resizeAspectFill
            faceLayer.masksToBounds = true
            faceLayer.cornerCurve = .continuous
        }
        faceLayer.opacity = 0
        coverContainer.layer.insertSublayer(faceLayer, at: 0)
    }

    /// 某个进度下每一层的值（layer、keyPath、值）：摆放和关键帧动画共用这一份，两边画面完全一致。
    private func values(_ progress: CGFloat) -> [(CALayer, String, Any)] {
        let raw = ReaderBookTransitionMath.clamp(progress)
        // 书脊模式：q 是「翻开」那一段的进度（转书阶段为 0），之后和网格封面同一套模型。
        let turnEnd = Self.turnEnd
        let p = spineMode ? ReaderBookTransitionMath.phase(raw, turnEnd, 1) : raw
        let turning = spineMode && raw < turnEnd
        let u = spineMode ? ReaderBookTransitionMath.phase(raw, 0, turnEnd) : 1
        let angle = u * .pi / 2
        var spineRect = CGRect.zero
        let frame: CGRect
        if spineMode {
            if turning {
                // 书转过来：书脊变窄、封面由窄变宽（简化的透视），整本书从书架上的位置移到抽出来的位置。
                let scale = ReaderBookTransitionMath.lerp(1, faceFrame.height / max(closedFrame.height, 1), u)
                let height = closedFrame.height * scale
                let spineWidth = closedFrame.width * scale * cos(angle)
                let faceWidth = faceFrame.width * sin(angle)
                let total = spineWidth + faceWidth
                let cx = ReaderBookTransitionMath.lerp(closedFrame.midX, faceFrame.midX, u)
                let cy = ReaderBookTransitionMath.lerp(closedFrame.midY, faceFrame.midY, u)
                let x0 = cx - total / 2
                spineRect = CGRect(x: x0, y: cy - height / 2, width: max(spineWidth, 0.5), height: height)
                frame = CGRect(x: x0 + spineWidth, y: cy - height / 2, width: max(faceWidth, 0.5), height: height)
            } else {
                frame = ReaderBookTransitionMath.lerp(faceFrame, openFrame, p)
                spineRect = CGRect(x: faceFrame.minX, y: faceFrame.minY, width: 0.5, height: faceFrame.height)
            }
        } else {
            frame = ReaderBookTransitionMath.frame(p, closed: closedFrame, open: openFrame)
        }
        let radius = spineMode
            ? ReaderBookTransitionMath.cornerRadius(p, closed: turning ? min(faceRadius, frame.width / 2) : faceRadius, open: openRadius)
            : ReaderBookTransitionMath.cornerRadius(p, closed: closedRadius, open: openRadius)
        let size = CGRect(origin: .zero, size: frame.size)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        // 书页只改变换，不改大小：里面的排版不会在动画中重新布局。
        let scaleX = max(frame.width / max(pageSize.width, 1), 0.001)
        let scaleY = max(frame.height / max(pageSize.height, 1), 0.001)
        var cover = CATransform3DIdentity
        cover.m34 = -1 / 900
        cover = CATransform3DRotate(cover, -ReaderBookTransitionMath.coverAngle(p), 0, 1, 0)
        let coverOpacity = ReaderBookTransitionMath.coverOpacity(p)
        // 转书时封面刚转过来那一下偏暗（侧着看），转正后变亮。
        let coverShadeOpacity = turning ? 0.35 * cos(angle) : ReaderBookTransitionMath.coverShade(p)
        let spineShadowOpacity = ReaderBookTransitionMath.spineShadow(p)
        // 转书阶段书页藏在封面后面（封面还没铺满时书页会从旁边露出来）。
        let pageOpacity: Float = turning ? 0 : 1
        let spineWidth = min(pageSize.width * 0.18, frame.width)
        return [
            (backdrop.layer, "opacity", NSNumber(value: Float(backdropMaxAlpha * ReaderBookTransitionMath.backdropAlpha(p)))),
            (shadowView.layer, "bounds", NSValue(cgRect: size)),
            (shadowView.layer, "position", NSValue(cgPoint: center)),
            (shadowView.layer, "shadowOpacity", NSNumber(value: Float(ReaderBookTransitionMath.shadowOpacity(p)))),
            (shadowView.layer, "shadowPath", UIBezierPath(roundedRect: size, cornerRadius: radius).cgPath),
            (shadowView.layer, "shadowOffset", NSValue(cgSize: CGSize(width: -10 * ReaderBookTransitionMath.phase(p, 0.04, 0.55), height: 10))),
            (page.layer, "position", NSValue(cgPoint: center)),
            (page.layer, "transform", NSValue(caTransform3D: CATransform3DMakeScale(scaleX, scaleY, 1))),
            (page.layer, "cornerRadius", NSNumber(value: Double(radius / scaleX))),
            (page.layer, "opacity", NSNumber(value: pageOpacity)),
            (pageShade.layer, "bounds", NSValue(cgRect: size)),
            (pageShade.layer, "position", NSValue(cgPoint: center)),
            (spineShadow, "bounds", NSValue(cgRect: CGRect(x: 0, y: 0, width: spineWidth, height: frame.height))),
            (spineShadow, "position", NSValue(cgPoint: CGPoint(x: spineWidth / 2, y: frame.height / 2))),
            (spineShadow, "opacity", NSNumber(value: Float(spineShadowOpacity))),
            (coverContainer.layer, "bounds", NSValue(cgRect: size)),
            (coverContainer.layer, "position", NSValue(cgPoint: center)),
            (coverView.layer, "bounds", NSValue(cgRect: size)),
            (coverView.layer, "position", NSValue(cgPoint: CGPoint(x: 0, y: frame.height / 2))),
            (coverView.layer, "transform", NSValue(caTransform3D: cover)),
            (coverView.layer, "opacity", NSNumber(value: Float(coverOpacity))),
            (coverView.layer, "cornerRadius", NSNumber(value: Double(radius))),
            (spineHolder.layer, "bounds", NSValue(cgRect: CGRect(origin: .zero, size: spineRect.size))),
            (spineHolder.layer, "position", NSValue(cgPoint: CGPoint(x: spineRect.midX, y: spineRect.midY))),
            (spineHolder.layer, "opacity", NSNumber(value: Float(spineMode && turning ? 1 : 0))),
            (coverSnapshotLayer, "bounds", NSValue(cgRect: CGRect(origin: .zero, size: spineRect.size))),
            (coverSnapshotLayer, "position", NSValue(cgPoint: .zero)),
            (coverShade, "bounds", NSValue(cgRect: size)),
            (coverShade, "position", NSValue(cgPoint: center.applying(CGAffineTransform(translationX: -frame.minX, y: -frame.minY)))),
            (coverShade, "opacity", NSNumber(value: Float(coverShadeOpacity))),
            (faceLayer, "bounds", NSValue(cgRect: size)),
            (faceLayer, "position", NSValue(cgPoint: CGPoint(x: frame.width / 2, y: frame.height / 2))),
            (faceLayer, "cornerRadius", NSNumber(value: Double(radius))),
            (faceLayer, "opacity", NSNumber(value: Float(hasFace ? 1 - ReaderBookTransitionMath.phase(p, 0.5, 0.86) : 0))),
        ]
    }

    /// 没有书脊截图时给一层不显示的占位图层，关键帧列表结构保持不变。
    private lazy var coverSnapshotLayer: CALayer = coverSnapshot?.layer ?? CALayer()

    /// 按进度摆好每一层（不带隐式动画）。
    func apply(_ progress: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (layer, keyPath, value) in values(progress) { layer.setValue(value, forKeyPath: keyPath) }
        CATransaction.commit()
    }

    /// 从 from 播到 to（打开 0 → 1 用 smoothstep，合上 1 → 0 用 ease-out cubic）。
    /// 整段先按模型采样成关键帧交给 Core Animation 在渲染进程里播：同时呈现阅读页、排版第一页时主线程再忙也不掉帧。
    func play(from: CGFloat, to: CGFloat, duration: TimeInterval = ReaderBookTransitionMath.duration,
              completion: @escaping () -> Void) {
        let opening = to > from
        let samples = 72
        let frames = (0...samples).map { index -> [(CALayer, String, Any)] in
            let t = CGFloat(index) / CGFloat(samples)
            // 书脊模式合上时也用两头慢的曲线：最后一段要看清书转回书脊、插回书架，不能一下子落进去。
            let eased = opening || spineMode ? ReaderBookTransitionMath.openingProgress(t) : ReaderBookTransitionMath.closingFraction(t)
            return values(ReaderBookTransitionMath.lerp(from, to, eased))
        }
        let keyTimes = (0...samples).map { NSNumber(value: Double($0) / Double(samples)) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)
        // 模型层先落到终点：动画移除的那一刻画面就是终点，不会跳回起点。
        for (layer, keyPath, value) in frames[samples] { layer.setValue(value, forKeyPath: keyPath) }
        for column in frames[0].indices {
            let (layer, keyPath, _) = frames[0][column]
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = frames.map { $0[column].2 }
            animation.keyTimes = keyTimes
            animation.duration = max(duration, 0.01)
            animation.calculationMode = .linear
            animation.isRemovedOnCompletion = true
            layer.add(animation, forKey: "readerBook.\(keyPath)")
        }
        CATransaction.commit()
    }

    func cancel() {
        root.layer.removeAllAnimations()
        for layer in [backdrop.layer, shadowView.layer, page.layer, pageShade.layer, spineShadow,
                      coverContainer.layer, coverView.layer, coverShade, coverSnapshotLayer, faceLayer, spineHolder.layer] {
            layer.removeAllAnimations()
        }
    }
}

/// 开合书动画用到的封面图：和书架封面同一张（内存 / 磁盘缓存里取，不发网络请求）。
@MainActor enum ReaderBookCoverImage {
    static func image(for address: String?) -> UIImage? {
        guard let address = address?.trimmingCharacters(in: .whitespacesAndNewlines), !address.isEmpty else { return nil }
        if address.hasPrefix("data:image/") { return CoverImageCache.shared.inlineImage(for: address) }
        if let url = URL(string: address), url.isFileURL { return UIImage(contentsOfFile: url.path) }
        if address.hasPrefix("/") { return UIImage(contentsOfFile: address) }
        guard let request = CoverRequest(address: address) else { return nil }
        return CoverImageCache.shared.cachedImage(for: request.url)
    }

    static func cornerRadius(for frame: CGRect) -> CGFloat {
        BookshelfCover.cornerRadius(width: frame.width)
    }

    /// 屏幕上某一块（书架上的封面）截成图（封面图缓存里没有时用）。
    static func snapshot(of frame: CGRect, in view: UIView, afterScreenUpdates: Bool = false) -> UIImage? {
        guard frame.width > 1, frame.height > 1 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        return UIGraphicsImageRenderer(size: frame.size, format: format).image { _ in
            view.drawHierarchy(in: CGRect(origin: CGPoint(x: -frame.minX, y: -frame.minY), size: view.bounds.size),
                               afterScreenUpdates: afterScreenUpdates)
        }
    }

    /// 没有位图的 UIImage（CIImage 做的）画成位图，图层内容才能用。
    static func bitmap(_ image: UIImage) -> CGImage? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        return UIGraphicsImageRenderer(size: image.size).image { _ in image.draw(at: .zero) }.cgImage
    }

}

/// 打开书（参考 Yuedu-reader 的 ReaderCardTransitionAnimator）：阅读页先不带动画地呈现在下面，
/// 这一层用书架截图盖住它；等阅读页排好第一页，截下这一页当书页，书架上的封面以左边书脊为轴翻开、
/// 同时整本书从书架上的位置放大到整屏，翻开时就能看到书页上的正文（不是一张白纸），落定后直接换成真的阅读页。
@MainActor enum ReaderBookOpener {
    private static var window: UIWindow?
    private static var stage: ReaderBookStage?
    private static var generation = 0
    private static var loading: UIView?

    /// 能播就播并返回 true（调用方随后不带动画地呈现阅读页）；书不在书架上可见时返回 false。
    @discardableResult
    static func open(bookURL: String, coverAddress: String?, paperColor: UIColor, paperImage: UIImage?,
                     present: @escaping @MainActor () -> Void) -> Bool {
        guard !UIAccessibility.isReduceMotionEnabled,
              let keyWindow = keyWindow(),
              let scene = keyWindow.windowScene,
              let closed = ReaderCloseTargets.openFrame(for: bookURL, in: keyWindow.bounds),
              closed.width > 4, closed.height > 4 else { return false }
        finish()
        generation += 1
        let token = generation
        ReaderOpenSignal.ready = false
        let bounds = keyWindow.bounds
        let spine = ReaderCloseTargets.isSpine(closed)
        // 书脊：用书架上这根书脊的截图（还没藏起来时截）；封面：封面图，缓存里没有时截书架上那一块。
        let cover = spine ? nil
            : (ReaderBookCoverImage.image(for: coverAddress) ?? ReaderBookCoverImage.snapshot(of: closed, in: keyWindow))
        let spineSnapshot = spine ? keyWindow.resizableSnapshotView(from: closed, afterScreenUpdates: false, withCapInsets: .zero) : nil

        let overlay = UIWindow(windowScene: scene)
        overlay.frame = bounds
        overlay.windowLevel = .normal + 1
        overlay.backgroundColor = .clear
        let root = ReaderBookOverlayController()
        root.statusBarStyleSource = keyWindow.rootViewController
        overlay.rootViewController = root
        // 点下去立刻开始（之前先等阅读页排好再翻，点了之后会停顿半秒多）。书页先是阅读页的纸，
        // 阅读页排好第一页后把正文截图叠到纸上（随书一起缩放），翻开时就能看到正文。
        let paper = paperView(bounds.size, paperColor, paperImage)
        let book = ReaderCloseTargets.bookFrame(for: closed)
        let stage = ReaderBookStage(bounds: bounds, closedFrame: book,
                                    closedRadius: ReaderBookCoverImage.cornerRadius(for: book),
                                    openFrame: bounds, openRadius: 0,
                                    page: paper, pageSize: bounds.size, cover: cover,
                                    backdropColor: paperColor, backdropMaxAlpha: 1, flipsCover: !spine,
                                    coverSnapshot: spineSnapshot,
                                    face: spine ? ReaderBookCoverImage.image(for: coverAddress) : nil)
        root.view.addSubview(stage.root)
        stage.apply(0)
        // 这一层先只有停在书架原位的那本书（和书架上的一模一样），其余透明、露出真实的书架。
        overlay.isHidden = false
        window = overlay
        self.stage = stage
        // 书架上的这本书藏起来（仿真书架上它后面的书、层板都还在），下一轮刷新后把这样的书架截下来垫在动画下面，
        // 再呈现阅读页（不带动画，盖在截图下面）。不再用一块底色去抹封面（会在封面四周留出一圈边框）。
        ReaderBookTransitionState.shared.hiddenBookURL = bookURL
        Task { @MainActor in
            // 等一帧，让书架按「藏起这本书」刷新完再截。
            try? await Task.sleep(nanoseconds: 20_000_000)
            guard token == generation, window === overlay else { return }
            if let shelf = keyWindow.snapshotView(afterScreenUpdates: true) {
                shelf.frame = bounds
                root.view.insertSubview(shelf, at: 0)
            }
            present()
            start(stage: stage, paper: paper, overlay: overlay, keyWindow: keyWindow, token: token)
        }
        return true
    }

    private static func start(stage: ReaderBookStage, paper: UIView, overlay: UIWindow, keyWindow: UIWindow, token: Int) {
        let gate = OpenGate()
        stage.play(from: 0, to: 1, duration: stage.preferredDuration) {
            gate.animationDone = true
            reveal(gate, overlay: overlay, token: token)
            // 书已经翻开铺满，正文还没好：稍等一下再浮出「加载中」（很快就好时不闪一下）。
            guard !gate.contentShown else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard token == generation, window === overlay, !gate.contentShown, loading == nil,
                      let host = overlay.rootViewController?.view else { return }
                let indicator = loadingView(on: paper.backgroundColor ?? .white)
                indicator.center = CGPoint(x: host.bounds.midX, y: host.bounds.midY)
                indicator.alpha = 0
                host.addSubview(indicator)
                loading = indicator
                UIView.animate(withDuration: 0.2) { indicator.alpha = 1 }
            }
        }
        Task { @MainActor in
            // 只等阅读页自己报告「第一页能看了」（正文排好、出错页、媒体页都会报告），最多约 6 秒；
            // 之前还看合书手势装没装上，旧阅读页残留的状态会让动画层提前拿掉，露出空白过渡页和返回箭头。
            var waited = 0
            while waited < 200, !ReaderOpenSignal.ready, token == generation, window === overlay {
                try? await Task.sleep(nanoseconds: 30_000_000)
                waited += 1
            }
            // 排好后再等两三帧让第一页真正画到屏幕上。
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard token == generation, window === overlay else { return }
            gate.contentShown = true
            reveal(gate, overlay: overlay, token: token)
        }
    }

    /// 动画播完、正文也截好了才拿掉动画层。
    @MainActor private final class OpenGate {
        var contentShown = false
        var animationDone = false
    }

    private static func reveal(_ gate: OpenGate, overlay: UIWindow, token: Int) {
        guard token == generation, window === overlay, gate.contentShown, gate.animationDone else { return }
        // 书页已经铺满整屏，就是下面的阅读页：拿掉这一层（稍微淡一下）。
        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut]) {
            overlay.alpha = 0
        } completion: { _ in
            if window === overlay { finish() }
        }
    }

    /// 书页上的「加载中」：小转圈加一行字，颜色跟着纸色深浅走。
    private static func loadingView(on paper: UIColor) -> UIView {
        var white: CGFloat = 1
        paper.getWhite(&white, alpha: nil)
        let ink = white < 0.5 ? UIColor.white : UIColor.black
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = ink.withAlphaComponent(0.7)
        spinner.startAnimating()
        let label = UILabel()
        label.text = "加载中"
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = ink.withAlphaComponent(0.55)
        let stack = UIStackView(arrangedSubviews: [spinner, label])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 8
        stack.frame = CGRect(origin: .zero, size: stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize))
        return stack
    }

    private static func paperView(_ size: CGSize, _ color: UIColor, _ image: UIImage?) -> UIView {
        let paper = UIView(frame: CGRect(origin: .zero, size: size))
        paper.backgroundColor = color
        if let image {
            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.frame = paper.bounds
            paper.addSubview(imageView)
        }
        return paper
    }

    /// 最上面呈现着的那一页（刚呈现的阅读页）。
    private static func topPresentedView(in window: UIWindow) -> UIView? {
        var top = window.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        guard let top, top !== window.rootViewController, top.view.window != nil else { return nil }
        return top.view
    }

    static func finish() {
        loading?.removeFromSuperview()
        loading = nil
        if window != nil { ReaderBookTransitionState.shared.hiddenBookURL = nil }
        stage?.cancel()
        stage = nil
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return active?.windows.first { $0.isKeyWindow } ?? active?.windows.first
    }
}

/// 动画层的根控制器：状态栏跟着下面的界面走，不让动画期间状态栏变色。
private final class ReaderBookOverlayController: UIViewController {
    weak var statusBarStyleSource: UIViewController?

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        var top = statusBarStyleSource
        while let presented = top?.presentedViewController { top = presented }
        return top?.preferredStatusBarStyle ?? .default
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
    var coverAddress: String? = nil
    /// 能不能直接合上；返回 false 时阅读页自己处理（例如先问要不要加入书架），这一页弹回。
    var canClose: () -> Bool
    /// 不带动画地关掉阅读页（动画已经由手势做完）。
    var close: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.isEnabled = isEnabled
        controller.bookURL = bookURL
        controller.coverAddress = coverAddress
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
        /// 这本书的封面地址（合上书时封面用同一张图）。
        var coverAddress: String?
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

        /// 阅读页已经在屏幕上（开书动画等它排好第一页）。
        var isHostOnScreen: Bool { host?.view.window != nil }

        func uninstall() {
            if let pan { pan.view?.removeGestureRecognizer(pan) }
            pan = nil
            if ReaderBookCloser.active === self { ReaderBookCloser.active = nil }
            // 阅读页没了（不管怎么关的）：书架排序恢复正常。
            ShelfOrderFreeze.shared.thaw()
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
            // 书架露出来了：解冻排序（不带动画），让书架先按最新的阅读时间排好，合书时缩回这本书现在的位置；
            // 书从「想读」变成「正在读」时书架切到它现在所在的标签。
            ShelfOrderFreeze.shared.thaw(following: bookURL)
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
            isSettling = true
            beginInteraction(host: host)
            // 等两三帧：书架放回窗口、按新顺序排好（必要时切到书现在所在的标签）、各本书的位置记好之后再合；
            // 切标签后新位置要多等一两帧才登记上，最多再等约 0.25 秒。
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 50_000_000)
                let bounds = host.view.window?.bounds ?? UIScreen.main.bounds
                var waited = 0
                while waited < 8, ReaderCloseTargets.frame(for: self.bookURL, in: bounds) == nil {
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    waited += 1
                }
                self.finishClose()
            }
            return true
        }

        /// 合上（参考 Yuedu-reader 的开合书动画，和打开书是同一个模型反着播）：
        /// 这一页一边缩回书架上这本书的封面位置，一边被封面从左边书脊翻过来盖上，最后严丝合缝落在书架封面上。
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
            let targetFrame = ReaderCloseTargets.frame(for: bookURL, in: bounds).map(ReaderCloseTargets.bookFrame)
            guard let target = targetFrame, !UIAccessibility.isReduceMotionEnabled else {
                spinAway(pageSnapshot, from: start, radius: startRadius, window: window, bounds: bounds)
                return
            }
            // 封面：优先用和书架同一张封面图（清楚）；缓存里没有时截书架上那一块。
            let spine = ReaderCloseTargets.isSpine(target)
            // 书脊不用封面图（缩回去的是书脊，不是封面），用系统截下的那根书脊（Metal 画的书脊画成位图是空白）。
            var spineSnapshot: UIView?
            if spine, let presenterView = host.presentingViewController?.view, presenterView.window != nil {
                presenterView.layoutIfNeeded()
                spineSnapshot = presenterView.resizableSnapshotView(from: presenterView.convert(target, from: nil),
                                                                    afterScreenUpdates: true, withCapInsets: .zero)
            }
            var cover = spine ? nil : ReaderBookCoverImage.image(for: coverAddress)
            if !spine, cover == nil, let presenterView = host.presentingViewController?.view, presenterView.window != nil {
                presenterView.layoutIfNeeded()
                cover = ReaderBookCoverImage.snapshot(of: presenterView.convert(target, from: nil), in: presenterView,
                                                     afterScreenUpdates: true)
            }
            // 从整屏开始合（返回按钮、上滑）：书后面先是一层底色，随书合上淡出、露出书架（和 Yuedu-reader 一样）；
            // 边缘拖动后松手的，书后面已经露出压暗的书架，接着淡掉压暗。
            let fromFullScreen = abs(start.width - bounds.width) < 1 && abs(start.minX) < 1
            let backdropColor = host.presentingViewController?.view.backgroundColor ?? UIColor.systemBackground
            if fromFullScreen { dim?.alpha = 0 }
            // 阅读页截图当书页：按整屏大小布局，随书一起缩放（截图本身就是这一页现在的样子）。
            let stage = ReaderBookStage(bounds: bounds, closedFrame: target,
                                        closedRadius: ReaderBookCoverImage.cornerRadius(for: target),
                                        openFrame: start, openRadius: startRadius,
                                        page: pageSnapshot, pageSize: bounds.size, cover: cover,
                                        backdropColor: fromFullScreen ? backdropColor : .black,
                                        backdropMaxAlpha: fromFullScreen ? 1 : 0, flipsCover: !spine,
                                        coverSnapshot: spineSnapshot,
                                        face: spine ? ReaderBookCoverImage.image(for: coverAddress) : nil)
            window.addSubview(stage.root)
            stage.apply(1)
            hostView.alpha = 0
            ReaderBookTransitionState.shared.hiddenBookURL = bookURL
            // 书后面压暗的那层随书合上淡掉，露出书架。
            if let dim {
                UIView.animate(withDuration: ReaderBookTransitionMath.duration * 0.7, delay: 0, options: [.curveEaseOut]) {
                    dim.alpha = 0
                }
            }
            stage.play(from: 1, to: 0, duration: stage.preferredDuration) { [weak self, weak host] in
                ReaderBookTransitionState.shared.hiddenBookURL = nil
                // 等书架上的封面重新显示出来再拿掉动画里的那本书，不闪。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    stage.root.removeFromSuperview()
                }
                guard let self else { return }
                self.cleanUp(removePresenter: false)
                self.close?()
                Task { @MainActor in await self.restoreIfStillOpen(host) }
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

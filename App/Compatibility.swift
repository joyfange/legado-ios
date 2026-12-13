import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

enum ReadingCompatibility {
    static var usesLegacyUI: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-uiLegacyCompatibility")
        #else
        false
        #endif
    }
}

struct ReadingNavigationStack<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            NavigationStack { content }
        } else {
            NavigationView { content }.navigationViewStyle(.stack)
        }
    }
}

/// 应用内统一的推入链接：所有二级及更深页面都隐藏底部 Tab 栏，
/// 只有书架、发现、统计、我的四个根页面显示底栏（同 hidesBottomBarWhenPushed）。
/// 与 SwiftUI.NavigationLink 同名，模块内的 NavigationLink { … } label: { … } 写法自动生效。
struct NavigationLink<Label: View, Destination: View>: View {
    private let destination: Destination
    private let label: Label

    init(@ViewBuilder destination: () -> Destination, @ViewBuilder label: () -> Label) {
        self.destination = destination()
        self.label = label()
    }

    init(destination: Destination, @ViewBuilder label: () -> Label) {
        self.destination = destination
        self.label = label()
    }

    var body: some View {
        SwiftUI.NavigationLink {
            destination.readingTabBarHidden()
        } label: {
            label
        }
    }
}

extension NavigationLink where Label == Text {
    init(_ titleKey: LocalizedStringKey, @ViewBuilder destination: () -> Destination) {
        self.init(destination: destination) { Text(titleKey) }
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, @ViewBuilder destination: () -> Destination) {
        self.init(destination: destination) { Text(title) }
    }
}

struct ReadingLabeledContent<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            LabeledContent(title) { content }
        } else {
            HStack {
                Text(title)
                Spacer()
                content.foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
        }
    }
}

extension ReadingLabeledContent where Content == Text {
    init(_ title: String, value: String) {
        self.init(title) { Text(value) }
    }
}

struct ReadingTextField: View {
    let title: String
    @Binding var text: String
    var axis: Axis

    init(_ title: String, text: Binding<String>, axis: Axis) {
        self.title = title
        _text = text
        self.axis = axis
    }

    var body: some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            TextField(title, text: $text, axis: axis)
        } else if axis == .vertical {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(AppFontStyle.caption.themed).foregroundStyle(.secondary)
                TextEditor(text: $text).frame(minHeight: 80).accessibilityLabel(title)
            }
        } else {
            TextField(title, text: $text)
        }
    }
}

struct ReadingShareLink<Label: View>: View {
    private let items: [Any]
    private let label: Label

    init(item: String, @ViewBuilder label: () -> Label) {
        items = [item]
        self.label = label()
    }

    init(item: URL, @ViewBuilder label: () -> Label) {
        items = [item]
        self.label = label()
    }

    var body: some View {
        Button { presentShareSheet() } label: { label }
    }

    private func presentShareSheet() {
        guard var presenter = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        guard !(presenter is UIActivityViewController) else { return }
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        presenter.present(activity, animated: true)
    }
}

extension ReadingShareLink where Label == SwiftUI.Label<Text, Image> {
    init(item: URL) {
        self.init(item: item) { SwiftUI.Label("分享", systemImage: "square.and.arrow.up") }
    }
}

struct ReadingPhotoPicker<Label: View>: View {
    let onData: (Data) -> Void
    let onError: (Error) -> Void
    @ViewBuilder var label: Label
    @State private var isPresented = false

    var body: some View {
        Button { isPresented = true } label: { label }
            .readingPhotoPicker(isPresented: $isPresented, onData: onData, onError: onError)
    }
}

private struct ReadingPhotoPickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onData: (Data) -> Void
    let onError: (Error) -> Void
    @State private var pendingResult: Result<Data, Error>?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: {
            let result = pendingResult
            pendingResult = nil
            switch result {
            case .success(let data): onData(data)
            case .failure(let error): onError(error)
            case nil: break
            }
        }) {
            ReadingPhotoPickerController { result in
                // Apply changes after the picker finishes dismissing, so a
                // Form update cannot remove its presenter mid-transition.
                pendingResult = result
                isPresented = false
            }
        }
    }
}

struct ReadingPhotoPickerController: UIViewControllerRepresentable {
    let onResult: @MainActor (Result<Data, Error>?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onResult: onResult) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onResult: @MainActor (Result<Data, Error>?) -> Void

        init(onResult: @escaping @MainActor (Result<Data, Error>?) -> Void) {
            self.onResult = onResult
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else { onResult(nil); return }
            loadImage(from: provider)
        }

        func loadImage(from provider: NSItemProvider) {
            let identifier = provider.registeredTypeIdentifiers.first {
                UTType($0)?.conforms(to: .image) == true
            } ?? UTType.image.identifier
            provider.loadDataRepresentation(forTypeIdentifier: identifier, completionHandler: didLoadImageData)
        }

        // Photos calls back on NSItemProvider-callback-queue. A method reference
        // preserves explicit nonisolation in optimized device builds, whereas a
        // closure here can infer MainActor and assert before reaching the Task.
        nonisolated private func didLoadImageData(_ data: Data?, _ error: (any Error)?) {
            let result: Result<Data, Error>
            if let data { result = .success(data) }
            else { result = .failure(error ?? CocoaError(.fileReadCorruptFile)) }
            Task { @MainActor [weak self] in
                self?.onResult(result)
            }
        }
    }
}

private struct ReadingLocalBookFileImporterModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onFiles: ([LocalBookImportFile]) -> Void
    let onError: (Error) -> Void
    @State private var pickedFiles: [LocalBookImportFile] = []
    @State private var pickerHasDismissed = false

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: {
            pickerHasDismissed = true
            deliverFilesWhenReady()
        }) {
            ReadingLocalBookFilePicker { files in
                pickedFiles = files
                isPresented = false
                deliverFilesWhenReady()
            } onCancel: {
                pickedFiles = []
                isPresented = false
            }
            .onAppear {
                pickedFiles = []
                pickerHasDismissed = false
            }
        }
    }

    private func deliverFilesWhenReady() {
        // Providers may return their copies before or after dismissing Files.
        guard pickerHasDismissed, !pickedFiles.isEmpty else { return }
        let files = pickedFiles
        pickedFiles = []
        guard files.allSatisfy({ LocalBookService.canImport($0.url) && !$0.url.hasDirectoryPath }) else {
            onError(LocalBookError.unsupportedFormat)
            return
        }
        onFiles(files)
    }
}

private struct ReadingLocalBookFilePicker: UIViewControllerRepresentable {
    let onPick: @MainActor ([LocalBookImportFile]) -> Void
    let onCancel: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Keep source JSON out of the local-book picker.
        let epub = UTType(filenameExtension: "epub") ?? UTType(importedAs: "org.idpf.epub-container")
        var types: [UTType] = [.plainText, epub]
        // PDF 和 CBZ / ZIP 漫画原样导入，用固定页阅读器读；音频（有声书）原样导入，用有声书播放器听。
        types.append(.pdf)
        types.append(.audio)
        // JSON 电子书（章节正文）导入时转成 EPUB；书源等配置 JSON 选了会提示不支持。
        types.append(.json)
        // MOBI / AZW3 / AZW / PRC、Markdown、HTML：导入时转成 EPUB（类型在 Info.plist 的 UTImportedTypeDeclarations 里声明）。
        var converted: [(String, String)] = [
            ("mobi", "org.mobipocket.mobi"), ("prc", "org.mobipocket.mobi"),
            ("azw3", "com.amazon.azw"), ("azw", "com.amazon.azw"),
            ("md", "net.daringfireball.markdown"), ("markdown", "net.daringfireball.markdown")
        ]
        converted += [
            ("cbz", "com.macitbetter.cbz-archive"), ("zip", "public.zip-archive"),
            ("html", "public.html"), ("htm", "public.html"), ("xhtml", "public.xhtml"),
            ("m4b", "com.apple.protected-mpeg-4-audio"), ("flac", "org.xiph.flac"), ("audiobook", "public.zip-archive")
        ]
        for (fileExtension, identifier) in converted {
            let type = UTType(filenameExtension: fileExtension) ?? UTType(importedAs: identifier)
            if !types.contains(type) { types.append(type) }
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: ReadingLocalBookFilePicker

        init(parent: ReadingLocalBookFilePicker) { self.parent = parent }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { parent.onCancel() }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.onPick(urls.map { LocalBookImportFile(url: $0) })
        }
    }
}

enum ReadingSheetDetent { case medium, large }

extension View {
    func readingLocalBookFileImporter(
        isPresented: Binding<Bool>,
        onFiles: @escaping ([LocalBookImportFile]) -> Void,
        onError: @escaping (Error) -> Void
    ) -> some View {
        modifier(ReadingLocalBookFileImporterModifier(isPresented: isPresented, onFiles: onFiles, onError: onError))
    }

    func readingPhotoPicker(
        isPresented: Binding<Bool>,
        onData: @escaping (Data) -> Void,
        onError: @escaping (Error) -> Void
    ) -> some View {
        modifier(ReadingPhotoPickerModifier(isPresented: isPresented, onData: onData, onError: onError))
    }

    /// 横向滚动按子视图对齐停下（iOS 17+）；更早的系统保持普通滚动。
    @ViewBuilder
    func readingViewAlignedScrolling() -> some View {
        if #available(iOS 17.0, *) { scrollTargetBehavior(.viewAligned) }
        else { self }
    }

    @ViewBuilder
    func readingScrollTargetLayout() -> some View {
        if #available(iOS 17.0, *) { scrollTargetLayout() }
        else { self }
    }

    @ViewBuilder
    func readingNumericTransition() -> some View {
        if #available(iOS 16.0, *) { contentTransition(.numericText()) }
        else { self }
    }

    @ViewBuilder
    func readingNavigationDestination<Destination: View>(
        isPresented: Binding<Bool>, @ViewBuilder destination: () -> Destination
    ) -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            let page = destination()
            navigationDestination(isPresented: isPresented) { page.readingTabBarHidden() }
        } else {
            let page = destination()
            background(SwiftUI.NavigationLink(isActive: isPresented) { page.readingTabBarHidden() } label: { EmptyView() }.hidden())
        }
    }

    @ViewBuilder
    func readingScrollContentBackgroundHidden() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            scrollContentBackground(.hidden)
        } else {
            background(ReadingUIKitConfiguration { controller in
                func clearTables(in view: UIView) {
                    if let table = view as? UITableView { table.backgroundColor = .clear }
                    for child in view.subviews { clearTables(in: child) }
                }
                if let parent = controller.parent { clearTables(in: parent.view) }
            })
        }
    }

    @ViewBuilder
    func readingScrollDismissesKeyboard() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            scrollDismissesKeyboard(.immediately)
        } else {
            simultaneousGesture(DragGesture().onChanged { _ in
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            })
        }
    }

    @ViewBuilder
    func readingNavigationBarBackground() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            toolbarBackground(ReadingTheme.canvas, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        } else {
            background(ReadingUIKitConfiguration { controller in
                let appearance = UINavigationBarAppearance()
                appearance.configureWithOpaqueBackground()
                appearance.backgroundColor = UIColor(ReadingTheme.canvas)
                controller.navigationController?.navigationBar.standardAppearance = appearance
                controller.navigationController?.navigationBar.scrollEdgeAppearance = appearance
            })
        }
    }

    /// 固定标题下面的滚动区：顶部不加系统的滚动边缘效果（iOS 26 会在上沿叠一层模糊 / 提亮），
    /// 标题区和内容区共用同一张页面背景，中间没有色差或接缝；内容滑到上沿直接裁掉。
    @ViewBuilder
    func readingTopScrollEdgeHidden() -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
    }

    @ViewBuilder
    func readingTabBarBackground(classic: Bool = true) -> some View {
        // 外观主题「经典底栏」：实色整条底栏；关闭时用系统半透明（iOS 26 为悬浮玻璃）底栏。
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            if classic {
                toolbarBackground(ReadingTheme.canvas, for: .tabBar).toolbarBackground(.visible, for: .tabBar)
            } else {
                toolbarBackground(.automatic, for: .tabBar)
            }
        } else {
            background(ReadingUIKitConfiguration { controller in
                let appearance = UITabBarAppearance()
                if classic {
                    appearance.configureWithOpaqueBackground()
                    appearance.backgroundColor = UIColor(ReadingTheme.canvas)
                } else {
                    appearance.configureWithDefaultBackground()
                }
                controller.tabBarController?.tabBar.standardAppearance = appearance
                controller.tabBarController?.tabBar.scrollEdgeAppearance = appearance
            })
        }
    }

    /// 按条件隐藏底栏，不改变视图身份（书架多选时用，滚动位置不会丢）。
    @ViewBuilder
    func readingTabBarHidden(_ hidden: Bool) -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            // 不隐藏时用 .automatic，不能用 .visible：根视图上写死 .visible 会压过进入阅读页后
            // 阅读页自己的 .hidden，导致阅读页下面还留着底栏。
            toolbar(hidden ? .hidden : .automatic, for: .tabBar)
        } else {
            background { if hidden { ReadingHiddenTabBar() } }
        }
    }

    @ViewBuilder
    func readingTabBarHidden() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            toolbar(.hidden, for: .tabBar)
        } else {
            background(ReadingHiddenTabBar())
        }
    }

    @ViewBuilder
    func readingHomeIndicatorHidden(_ hidden: Bool) -> some View {
        if #available(iOS 16.0, *) {
            persistentSystemOverlays(hidden ? .hidden : .automatic)
        } else {
            self
        }
    }

    @ViewBuilder
    func readingPresentationDetents(_ detents: [ReadingSheetDetent]) -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            presentationDetents(Set(detents.map { $0 == .medium ? PresentationDetent.medium : .large }))
        } else {
            background(ReadingUIKitConfiguration { controller in
                var current: UIViewController? = controller
                while let candidate = current {
                    if let sheet = candidate.presentationController as? UISheetPresentationController {
                        sheet.detents = detents.map { $0 == .medium ? .medium() : .large() }
                        break
                    }
                    current = candidate.parent
                }
            })
        }
    }

    /// 配合 `readingLivePreviewSheet`：半屏面板不压暗背景，背后的页面仍能收到点击——
    /// 之前点面板外面会翻页、打开书、拖动书架。面板显示时在背后盖一层透明挡板，
    /// 点面板以外的任何地方只会收起面板，不会操作后面的内容。
    func dismissesSheetOnOutsideTap(_ isPresented: Binding<Bool>) -> some View {
        overlay {
            if isPresented.wrappedValue {
                Color.black.opacity(0.002)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { isPresented.wrappedValue = false }
                    .accessibilityHidden(true)
            }
        }
    }

    /// 半屏且不压暗背景的面板：调整阅读样式时能直接看到后面正文的变化。
    @ViewBuilder
    func readingLivePreviewSheet() -> some View {
        if #available(iOS 16.4, *), !ReadingCompatibility.usesLegacyUI {
            presentationDetents([.medium])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationContentInteraction(.scrolls)
        } else if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            presentationDetents([.medium])
                .background(ReadingUIKitConfiguration { controller in
                    var current: UIViewController? = controller
                    while let candidate = current {
                        if let sheet = candidate.presentationController as? UISheetPresentationController {
                            if sheet.largestUndimmedDetentIdentifier != .medium { sheet.largestUndimmedDetentIdentifier = .medium }
                            break
                        }
                        current = candidate.parent
                    }
                })
        } else {
            background(ReadingUIKitConfiguration { controller in
                var current: UIViewController? = controller
                while let candidate = current {
                    if let sheet = candidate.presentationController as? UISheetPresentationController {
                        sheet.detents = [.medium()]
                        if sheet.largestUndimmedDetentIdentifier != .medium { sheet.largestUndimmedDetentIdentifier = .medium }
                        break
                    }
                    current = candidate.parent
                }
            })
        }
    }

    @ViewBuilder
    func readingPresentationDragIndicator() -> some View {
        if #available(iOS 16.0, *), !ReadingCompatibility.usesLegacyUI {
            presentationDragIndicator(.visible)
        } else {
            background(ReadingUIKitConfiguration { controller in
                var current: UIViewController? = controller
                while let candidate = current {
                    if let sheet = candidate.presentationController as? UISheetPresentationController {
                        if !sheet.prefersGrabberVisible { sheet.prefersGrabberVisible = true }
                        break
                    }
                    current = candidate.parent
                }
            })
        }
    }
}

private struct ReadingUIKitConfiguration: UIViewControllerRepresentable {
    let configure: (UIViewController) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(configure: configure) }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.configure = configure }

    final class Controller: UIViewController {
        var configure: (UIViewController) -> Void

        init(configure: @escaping (UIViewController) -> Void) {
            self.configure = configure
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func loadView() { view = UIView(); view.isUserInteractionEnabled = false }
        override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); configure(self) }
        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); configure(self) }
    }
}

private struct ReadingHiddenTabBar: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        /// 所有二级页面都隐藏底栏：推入下一页时新页先出现、旧页后消失，用计数判断，
        /// 只有最后一个隐藏底栏的页面消失（回到根页面）时才重新显示底栏。
        private static var visibleCount = 0
        private weak var hiddenBar: UITabBar?
        private var counted = false

        override func loadView() { view = UIView(); view.isUserInteractionEnabled = false }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            guard let bar = tabBarController?.tabBar else { return }
            hiddenBar = bar
            if !counted {
                counted = true
                Self.visibleCount += 1
            }
            bar.isHidden = true
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard counted else { return }
            counted = false
            Self.visibleCount = max(Self.visibleCount - 1, 0)
            if Self.visibleCount == 0 { hiddenBar?.isHidden = false }
        }
    }
}

// MARK: - 系统分享 / 选文件（用 UIKit 直接弹出）

/// 分享面板和文件选择器直接用 UIKit 弹出：分享面板是系统自带的半屏浮动卡片（可上拉展开），
/// 文件选择器是可下滑关闭的卡片式页面，而不是包在 SwiftUI sheet 里铺满整个屏幕。
@MainActor
enum SystemPresenter {
    private static var pickerDelegate: PickerDelegate?

    static var topController: UIViewController? {
        guard var presenter = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController else { return nil }
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed { presenter = presented }
        return presenter
    }

    static func share(_ items: [Any], completion: (() -> Void)? = nil) {
        guard let presenter = topController, !(presenter is UIActivityViewController) else { completion?(); return }
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, _ in completion?() }
        if let popover = activity.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.maxY - 80, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        presenter.present(activity, animated: true)
    }

    static func pickDocument(types: [UTType], multiple: Bool = false, onPick: @escaping ([URL]) -> Void) {
        guard let presenter = topController, !(presenter is UIDocumentPickerViewController) else { onPick([]); return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = multiple
        let delegate = PickerDelegate { urls in
            pickerDelegate = nil
            onPick(urls)
        }
        pickerDelegate = delegate
        picker.delegate = delegate
        picker.modalPresentationStyle = .pageSheet
        if let sheet = picker.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 22
        }
        presenter.present(picker, animated: true)
    }

    private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
        let done: ([URL]) -> Void
        init(done: @escaping ([URL]) -> Void) { self.done = done }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(urls) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done([]) }
    }
}

extension View {
    /// 设置了 url 就弹出系统分享面板，关闭后清空。
    func systemShare(url: Binding<URL?>) -> some View {
        modifier(SystemShareModifier(url: url))
    }

    /// isPresented 变成 true 时弹出系统文件选择器（卡片式）。
    func systemFilePicker(isPresented: Binding<Bool>, types: [UTType], multiple: Bool = false,
                          onPick: @escaping ([URL]) -> Void) -> some View {
        modifier(SystemFilePickerModifier(isPresented: isPresented, types: types, multiple: multiple, onPick: onPick))
    }
}

private struct SystemShareModifier: ViewModifier {
    @Binding var url: URL?
    func body(content: Content) -> some View {
        content.onChange(of: url) { value in
            guard let value else { return }
            SystemPresenter.share([value]) { url = nil }
        }
    }
}

private struct SystemFilePickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let types: [UTType]
    let multiple: Bool
    let onPick: ([URL]) -> Void
    func body(content: Content) -> some View {
        content.onChange(of: isPresented) { value in
            guard value else { return }
            SystemPresenter.pickDocument(types: types, multiple: multiple) { urls in
                isPresented = false
                if !urls.isEmpty { onPick(urls) }
            }
        }
    }
}

extension View {
    /// 系统 Form / List 换成和设置页一致的主题外观：页面底用主题画布，每一行放在主题卡片（玻璃 / 透明 / 系统）上。
    func themedFormPage() -> some View {
        readingScrollContentBackgroundHidden()
            .background { AppThemeCanvas().ignoresSafeArea() }
    }

    func themedFormRows() -> some View {
        listRowBackground(ThemeCardSurface(radius: 0))
    }
}

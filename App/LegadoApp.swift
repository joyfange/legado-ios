import SwiftUI
import UIKit
import ObjectiveC
import MachO
import BackgroundTasks
import UserNotifications

@main
struct LegadoApp: App {
    @UIApplicationDelegateAdaptor(LegadoAppDelegate.self) private var appDelegate
    @StateObject private var sourceLibrary: SourceLibraryModel
    @StateObject private var bookLibrary: BookLibraryModel
    @StateObject private var replaceRuleLibrary: ReplaceRuleLibraryModel
    @StateObject private var readingActivity: ReadingActivityModel
    @StateObject private var rssLibrary: RSSLibraryModel
    @StateObject private var ruleSubscriptions: RuleSubscriptionModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var crashReport: CrashReportItem?

    init() {
        AppDiagnostics.shared.start()
        SourceWebViewExecutorRegistry.shared.register(WKSourceWebViewExecutor())
        let demo = ProcessInfo.processInfo.arguments.contains("-uiDemo")
        let sources = demo ? SourceLibraryModel.demo(sources: DemoContent.sources) : SourceLibraryModel.live()
        let books = demo ? BookLibraryModel.demo(books: DemoContent.books) : BookLibraryModel.live()
        _sourceLibrary = StateObject(wrappedValue: sources)
        _bookLibrary = StateObject(wrappedValue: books)
        if !demo {
            ShelfBackgroundRefresh.library = books
            ShelfBackgroundRefresh.sources = sources
            ShelfBackgroundRefresh.register()
        }
        _replaceRuleLibrary = StateObject(wrappedValue: demo
            ? ReplaceRuleLibraryModel.demo()
            : ReplaceRuleLibraryModel.live())
        _readingActivity = StateObject(wrappedValue: demo
            ? ReadingActivityModel.demo(bookmarks: DemoContent.bookmarks, records: DemoContent.readRecords)
            : ReadingActivityModel.live())
        _rssLibrary = StateObject(wrappedValue: RSSLibraryModel.live())
        _ruleSubscriptions = StateObject(wrappedValue: RuleSubscriptionModel())
    }

    var body: some Scene {
        WindowGroup {
            AppThemeShell { RootTabView() }
                .environmentObject(sourceLibrary)
                .environmentObject(bookLibrary)
                .environmentObject(replaceRuleLibrary)
                .environmentObject(readingActivity)
                .environmentObject(rssLibrary)
                .environmentObject(ruleSubscriptions)
                .task {
                    // 先读书架，首屏尽快显示书籍；书源较多时读取较慢，放在后面。
                    await bookLibrary.load()
                    await sourceLibrary.load()
                    if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-uiAutomationImportURL"),
                       ProcessInfo.processInfo.arguments.indices.contains(index + 1),
                       let url = URL(string: ProcessInfo.processInfo.arguments[index + 1]) {
                        await sourceLibrary.handleDeepLink(url)
                        if ProcessInfo.processInfo.arguments.contains("-uiAutomation") {
                            sourceLibrary.notice = nil
                        }
                    }
                    // 冷启动时别的应用送来的文件：场景代理先收下，这里界面准备好后取走导入；
                    // 再扫一遍系统放副本的 Inbox（onOpenURL 和场景代理都没送到时的兜底）。
                    for url in OpenedURLInbox.drain() { await handleOpened(url) }
                    await importDroppedBooks()
                    await replaceRuleLibrary.load()
                    await readingActivity.load()
                    await rssLibrary.load()
                    await ruleSubscriptions.load()
                    // 启动时更新书架（默认开启，和参考应用一样）：后台并发检查，不阻塞后面的初始化，有新章节时只提示一句。
                    if UserDefaults.standard.object(forKey: "auto_refresh") as? Bool ?? true {
                        Task {
                            await bookLibrary.checkForUpdates(
                                sources: sourceLibrary.sources,
                                onlyRead: UserDefaults.standard.bool(forKey: "onlyUpdateRead"),
                                quiet: true
                            )
                        }
                    }
                    await ruleSubscriptions.checkAutomaticUpdates(bookSources: sourceLibrary, rssSources: rssLibrary, replaceRules: replaceRuleLibrary)
                }
                .onAppear {
                    if let report = LegadoCrashLog.pendingReport {
                        LegadoCrashLog.pendingReport = nil
                        crashReport = CrashReportItem(text: report)
                    }
                }
                .sheet(item: $crashReport) { item in CrashReportSheet(report: item.text) }
                .onChange(of: scenePhase) { phase in
                    switch phase {
                    case .background:
                        LegadoCrashLog.markClean()
                        ShelfBackgroundRefresh.schedule()
                    case .active:
                        LegadoCrashLog.markActive()
                        Task { await importDroppedBooks() }
                        // 回到前台：距上次检查超过 30 分钟就再查一次更新，追更的书能及时出红点。
                        if !sourceLibrary.sources.isEmpty {
                            Task { await bookLibrary.checkForUpdatesIfStale(sources: sourceLibrary.sources) }
                        }
                    default: break
                    }
                }
                // 从 Telegram、微信、文件等「用其他应用打开 / 分享」送来的文件和链接：onOpenURL（参考 Yuedu-reader），
                // 再加场景代理（系统正式支持的方式，不再改写 SwiftUI 内部方法）和 Inbox 扫描两道兜底，按地址去重只导入一次。
                .onOpenURL { url in
                    importTrace("onOpenURL \(url.isFileURL ? url.path : (url.scheme ?? ""))")
                    Task { await handleOpened(url) }
                }
                .onReceive(NotificationCenter.default.publisher(for: OpenedURLInbox.notification)) { _ in
                    Task { for url in OpenedURLInbox.drain() { await handleOpened(url) } }
                }
        }
    }
}


extension LegadoApp {
    /// 看文件开头判断是不是书：EPUB 是 zip 且第一项是 mimetype=application/epub+zip；TXT 按能否解成文字判断。
    nonisolated static func sniffBookKind(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        guard head.count >= 4 else { return nil }
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            return String(decoding: head.prefix(200), as: UTF8.self).contains("application/epub+zip") ? "epub" : nil
        }
        // 只有没有扩展名的文件才按文字判断成 TXT（.json 等书源、规则文件照旧走原来的导入）。
        guard url.pathExtension.isEmpty, !head.contains(0) else { return nil }
        if let text = String(data: head, encoding: .utf8) {
            let first = text.trimmingCharacters(in: .whitespacesAndNewlines).first
            return first == "{" || first == "[" ? nil : "txt"
        }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: head, encoding: gb18030) != nil ? "txt" : nil
    }

    /// 别的应用送来的书先复制到本应用临时目录（参考 Yuedu-reader 的 SharedImportQueueDrainer）：
    /// · 在后台线程读：文件可能在「文件」App 的云盘里还没下载，主线程上等下载会卡住、被系统看门狗杀掉；
    /// · 用 NSFileCoordinator 读：别的应用 / 文件提供方正在写时也能拿到完整的文件；
    /// · 扩展名不对（Telegram 的缓存名等）按内容判断成 epub / txt，复制时改成正确扩展名。
    /// 不是书时返回 nil（交给主题 / 书源导入）。调用方在这期间保持安全作用域访问。
    nonisolated static func stageIncomingBook(_ url: URL) -> URL? {
        var staged: URL?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            let ext = readable.pathExtension.lowercased()
            let kind = ["epub", "txt"].contains(ext) ? ext : sniffBookKind(readable)
            guard let kind else { return }
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("IncomingBooks", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            var name = url.deletingPathExtension().lastPathComponent
            if name.isEmpty || name.hasPrefix(".") { name = "导入的书" }
            let target = folder.appendingPathComponent(name + "." + kind)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: readable, to: target)
                staged = target
            } catch {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        return staged
    }

    @MainActor
    func handleOpened(_ url: URL) async {
        importTrace("收到打开请求 \(url.isFileURL ? url.lastPathComponent : (url.scheme ?? ""))")
        guard OpenedURLInbox.claim(url) else { importTrace("重复送达，已在处理"); return }
        if url.isFileURL {
            // 整个导入期间保持安全作用域访问（原地打开的文件、文件提供方里的文件都需要），导入完才释放。
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if !ThemeFileCodec.recognizes(url) {
                let staged = await Task.detached(priority: .userInitiated) { Self.stageIncomingBook(url) }.value
                importTrace(staged == nil ? "复制失败 \(url.path)" : "已复制 \(staged!.lastPathComponent)")
                if let staged {
                    await importIncomingBook(staged, original: url)
                    return
                }
                if ["epub", "txt"].contains(url.pathExtension.lowercased()) {
                    // 明明是书却读不出来（没有权限、文件还没下载完等）：告诉用户，不再悄无声息。
                    importTrace("读取失败 \(url.path)")
                    sourceLibrary.notice = .init(kind: .error, title: "导入失败",
                                                 detail: "读不到「\(url.lastPathComponent)」，请在原来的 App 里等文件下载完再分享一次。")
                    return
                }
                importTrace("不是书：\(url.lastPathComponent)")
            }
        }
        // 主题文件（.mjtheme，或旧版主题 JSON）：先预览再导入。
        if url.isFileURL, ThemeFileCodec.recognizes(url) {
            ThemeOpenRouter.presentOpened(url) { sourceLibrary.notice = $0 }
            return
        }
        await sourceLibrary.load()
        if url.scheme?.lowercased() == "legado", url.path.lowercased() == "/replacerule" {
            await replaceRuleLibrary.load()
            await replaceRuleLibrary.importText(url.absoluteString)
            if let notice = replaceRuleLibrary.notice {
                sourceLibrary.notice = .init(kind: notice.kind == .error ? .error : .success, title: notice.title, detail: notice.detail)
                replaceRuleLibrary.notice = nil
            }
        } else { await sourceLibrary.handleDeepLink(url) }
    }

    @MainActor
    private func importIncomingBook(_ staged: URL, original: URL) async {
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        await bookLibrary.ensureLoaded()
        bookLibrary.clearError()
        await bookLibrary.importPickedLocalFiles([LocalBookImportFile(url: staged)])
        let failed = bookLibrary.errorMessage != nil
        let title = staged.deletingPathExtension().lastPathComponent
        importTrace(failed ? "导入失败 \(bookLibrary.errorMessage ?? "")" : "导入成功 \(staged.lastPathComponent)")
        sourceLibrary.notice = .init(kind: failed ? .error : .success,
                                     title: failed ? "导入失败" : "《\(title)》已加入书架",
                                     detail: bookLibrary.errorMessage ?? "可以在书架里打开阅读")
        // 系统放进本应用 Documents / tmp Inbox 的副本已经复制进书库，删掉，避免堆积、下次又导入一遍（别的应用里的原文件不动）。
        guard !failed else { return }
        let path = original.standardizedFileURL.resolvingSymlinksInPath().path
        let inboxes = [FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                       FileManager.default.temporaryDirectory]
            .compactMap { $0?.standardizedFileURL.resolvingSymlinksInPath().path }
        if inboxes.contains(where: { path.hasPrefix($0) }) { try? FileManager.default.removeItem(at: original) }
    }
}

/// 外部导入的每一步同时写进运行轨迹和「诊断日志」（设置里能直接分享），导入没反应时能看出断在哪一步。
func importTrace(_ step: String) {
    LegadoCrashLog.mark(step)
    DiagnosticLog.shared.record(category: "导入", message: step)
}

/// 场景代理收到的地址先放在这里，界面准备好后取走；同一地址几秒内只处理一次。
@MainActor
enum OpenedURLInbox {
    static let notification = Notification.Name("legado.openedURL")
    private static var pending: [URL] = []
    private static var recent: [String: Date] = [:]
    /// 正在导入的文件：「回到前台自动导入」看到它就跳过，避免两边同时导入同一个文件。
    static var inFlight: Set<String> = []

    static func post(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pending += urls
        NotificationCenter.default.post(name: notification, object: nil)
    }

    static func drain() -> [URL] {
        defer { pending = [] }
        return pending
    }

    static func claim(_ url: URL) -> Bool {
        let key = url.standardizedFileURL.absoluteString
        let now = Date()
        recent = recent.filter { now.timeIntervalSince($0.value) < 10 }
        guard recent[key] == nil else { return false }
        recent[key] = now
        inFlight.insert(url.standardizedFileURL.path)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            inFlight.remove(url.standardizedFileURL.path)
        }
        return true
    }
}

extension LegadoApp {
    /// 在系统「文件」App 里把 EPUB / TXT 放进「墨卷阅读」文件夹（或从别处「存储到文件 → 墨卷阅读」）后，
    /// 回到应用自动加入书架。以前这些文件只是躺在文件夹里，书架上一直看不到。
    @MainActor
    func importDroppedBooks() async {
        let fm = FileManager.default
        guard let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        var candidates: [URL] = []
        // 别的应用「用其他应用打开」时，系统把文件副本放在 tmp/<应用标识>-Inbox（iOS 13 起）或 Documents/Inbox。
        // 以前只扫 Documents，从微信、Telegram 分享过来的书就一直躺在 tmp 里没被导入。
        var folders = [documents, documents.appendingPathComponent("Inbox", isDirectory: true)]
        let tmp = fm.temporaryDirectory
        if let entries = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
            folders += entries.filter { $0.lastPathComponent.hasSuffix("-Inbox") || $0.lastPathComponent == "Inbox" }
        }
        for folder in folders {
            guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            // 应用自己写的闪退日志、运行轨迹也是 .txt，跳过。
            let ownLogs: Set<String> = [LegadoCrashLog.crashURL.lastPathComponent, LegadoCrashLog.trailURL.lastPathComponent,
                                        LegadoCrashLog.previousTrailURL.lastPathComponent, "闪退日志-已读.txt"]
            candidates += items.filter {
                !ownLogs.contains($0.lastPathComponent)
                    && !$0.lastPathComponent.contains("闪退日志") && !$0.lastPathComponent.contains("运行轨迹")
                    && ["epub", "txt"].contains($0.pathExtension.lowercased())
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
        }
        importTrace("扫描 Inbox：\(folders.map { $0.lastPathComponent }.joined(separator: ",")) 找到 \(candidates.count) 个")
        let busy = candidates.filter { OpenedURLInbox.inFlight.contains($0.standardizedFileURL.path) }
        if !busy.isEmpty {
            // 正在由 onOpenURL 导入的文件先跳过；它要是没导进来（副本还在），过一会儿再扫一次。
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                await importDroppedBooks()
            }
        }
        candidates = candidates.filter { !OpenedURLInbox.inFlight.contains($0.standardizedFileURL.path) }
        guard !candidates.isEmpty else { return }
        importTrace("扫描到待导入文件 \(candidates.map(\.lastPathComponent).joined(separator: ","))")
        // 稍等一下：从别的应用打开文件时 onOpenURL 往往紧跟着回到前台到来，让它先认领。
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        candidates = candidates.filter {
            !OpenedURLInbox.inFlight.contains($0.standardizedFileURL.path) && FileManager.default.fileExists(atPath: $0.path)
        }
        guard !candidates.isEmpty else { return }
        await bookLibrary.ensureLoaded()
        var added: [String] = []
        for url in candidates {
            guard OpenedURLInbox.claim(url) else { continue }
            bookLibrary.clearError()
            await bookLibrary.importPickedLocalFiles([LocalBookImportFile(url: url)])
            if bookLibrary.errorMessage == nil {
                added.append(url.deletingPathExtension().lastPathComponent)
                // 已复制进书库，移走原文件，避免下次再导入一遍。
                try? fm.removeItem(at: url)
            }
        }
        guard !added.isEmpty else { return }
        sourceLibrary.notice = .init(kind: .success,
                                     title: added.count == 1 ? "《\(added[0])》已加入书架" : "已加入 \(added.count) 本书",
                                     detail: "可以在书架里打开阅读")
    }
}

/// 场景代理：SwiftUI 会创建它并把场景事件转给它（系统正式支持的做法）。别的应用「用其他应用打开」送来的文件
/// 在这里先收下放进队列，界面取走导入；和 onOpenURL 重复送到的按地址去重。
final class LegadoSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        let urls = connectionOptions.urlContexts.map(\.url)
        importTrace("场景连接 文件数=\(urls.count) \(urls.map(\.lastPathComponent).joined(separator: ","))")
        Task { @MainActor in OpenedURLInbox.post(urls) }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        let urls = URLContexts.map(\.url)
        importTrace("场景收到文件 \(urls.map(\.lastPathComponent).joined(separator: ","))")
        Task { @MainActor in OpenedURLInbox.post(urls) }
    }
}

final class LegadoAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = LegadoSceneDelegate.self
        importTrace("建立场景 文件数=\(options.urlContexts.count)")
        let urls = options.urlContexts.map(\.url)
        if !urls.isEmpty { Task { @MainActor in OpenedURLInbox.post(urls) } }
        return configuration
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        LegadoCrashLog.install()
        if let url = launchOptions?[.url] as? URL {
            importTrace("启动参数带文件 \(url.lastPathComponent)")
            Task { @MainActor in OpenedURLInbox.post([url]) }
        }
        // 手机上旧版存下的「反向竖屏」会让打开书时闪退，换成竖向。
        if UIDevice.current.userInterfaceIdiom == .phone, UserDefaults.standard.string(forKey: "screenOrientation") == "4" {
            UserDefaults.standard.set("1", forKey: "screenOrientation")
        }
        return true
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ReaderScreenOrientation.supportedOrientations
    }
}

/// 闪退记录：未捕获的异常 / 致命信号（含栈溢出，信号处理跑在单独的栈上）写进应用文件夹的「闪退日志.txt」，
/// 同时记录打开书籍的每一步（「运行轨迹.txt」）。下次启动时如果上次异常退出，直接弹出日志，可一键复制。
enum LegadoCrashLog {
    nonisolated(unsafe) static var crashFD: Int32 = -1
    nonisolated(unsafe) static var header: UnsafeMutablePointer<CChar>?
    nonisolated(unsafe) static var trailFD: Int32 = -1

    /// 运行轨迹、闪退记录放在应用私有目录（「文件」App 里看不到）：没出错时用户什么也看不到；
    /// 只有上次闪退时，才把报告写成「闪退日志.txt」放进「文件」→「墨卷阅读」，方便发给开发者。
    static var directory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
    }
    static var visibleDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var crashURL: URL { directory.appendingPathComponent("闪退日志.txt") }
    static var trailURL: URL { directory.appendingPathComponent("运行轨迹.txt") }
    static var previousTrailURL: URL { directory.appendingPathComponent("上次运行轨迹.txt") }
    static let cleanMark = "【正常】"
    static let backgroundFlagKey = "legado.crashlog.inBackground"

    /// 上次运行异常退出时的报告（闪退日志 + 最后的运行轨迹），没有则为 nil。
    nonisolated(unsafe) static var pendingReport: String?

    @MainActor static func install() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // 旧版放在「文件」里的轨迹文件清掉（每次打开都多出来的「运行轨迹」）。
        for name in ["运行轨迹.txt", "上次运行轨迹.txt", "闪退日志-已读.txt"] {
            try? fm.removeItem(at: visibleDirectory.appendingPathComponent(name))
        }
        let oldCrash = visibleDirectory.appendingPathComponent("闪退日志.txt")
        if let size = (try? fm.attributesOfItem(atPath: oldCrash.path)[.size] as? NSNumber)?.intValue, size == 0 {
            try? fm.removeItem(at: oldCrash)
        }
        // 上次的轨迹：最后一行不是「正常」标记，说明是被系统杀掉或闪退。
        let previousTrail = (try? String(contentsOf: trailURL, encoding: .utf8)) ?? ""
        let crashText = (try? String(contentsOf: crashURL, encoding: .utf8)) ?? ""
        try? fm.removeItem(at: previousTrailURL)
        if !previousTrail.isEmpty { try? previousTrail.write(to: previousTrailURL, atomically: true, encoding: .utf8) }
        let lastLine = previousTrail.split(separator: "\n").last.map(String.init) ?? ""
        // 进了后台之后被划掉、或被系统回收内存，都不算闪退：以前只看最后一行，后台里界面还会写几行日志，
        // 每次划掉应用再打开都会弹「上次闪退记录」。
        let wasInBackground = UserDefaults.standard.bool(forKey: backgroundFlagKey)
        UserDefaults.standard.set(false, forKey: backgroundFlagKey)
        let abnormal = !previousTrail.isEmpty && !lastLine.contains(cleanMark) && !wasInBackground
        if !crashText.isEmpty || abnormal {
            let tail = previousTrail.split(separator: "\n").suffix(40).joined(separator: "\n")
            pendingReport = (crashText.isEmpty ? "（没有捕获到信号，可能被系统直接结束）\n" : crashText)
                + "\n—— 上次运行轨迹 ——\n" + tail
            // 出错了才放一份到「文件」里。
            try? pendingReport?.write(to: visibleDirectory.appendingPathComponent("闪退日志.txt"), atomically: true, encoding: .utf8)
            // 已经展示过的闪退日志改名保存，避免每次启动都弹。
            if !crashText.isEmpty {
                let old = directory.appendingPathComponent("闪退日志-已读.txt")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: crashURL, to: old)
            }
        }
        trailFD = open(trailURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        crashFD = open(crashURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] ?? "")(\(info?["CFBundleVersion"] ?? ""))"
        let base = String(UInt(bitPattern: _dyld_get_image_header(0)), radix: 16)
        header = strdup("\n==== 闪退 版本 \(version) 主程序基址 0x\(base) \(UIDevice.current.model) iOS \(UIDevice.current.systemVersion) ====\n")
        mark("启动 版本 \(version)")

        NSSetUncaughtExceptionHandler { exception in
            LegadoCrashLog.writeHeader()
            let text = "未捕获异常 \(exception.name.rawValue): \(exception.reason ?? "")\n"
                + exception.callStackSymbols.joined(separator: "\n") + "\n"
            LegadoCrashLog.writeRaw(text)
        }
        // 栈溢出时原来的栈已经用完，信号处理必须跑在另一块栈上。
        let stackSize = 256 * 1024
        var stack = stack_t()
        stack.ss_sp = UnsafeMutableRawPointer.allocate(byteCount: stackSize, alignment: 16)
        stack.ss_size = stackSize
        stack.ss_flags = 0
        sigaltstack(&stack, nil)
        for signalNumber in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = { number in
                LegadoCrashLog.writeHeader()
                LegadoCrashLog.writeSignal(number)
                if LegadoCrashLog.crashFD >= 0 {
                    var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 128)
                    let count = backtrace(&frames, 128)
                    backtrace_symbols_fd(&frames, count, LegadoCrashLog.crashFD)
                    fsync(LegadoCrashLog.crashFD)
                }
                signal(number, SIG_DFL)
                raise(number)
            }
            action.sa_flags = SA_ONSTACK
            sigemptyset(&action.sa_mask)
            sigaction(signalNumber, &action, nil)
        }
    }

    nonisolated(unsafe) private static let trailFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    /// 记录一步（打开书籍的各个阶段）。
    static func mark(_ step: String) {
        guard trailFD >= 0 else { return }
        let line = "\(trailFormatter.string(from: Date())) \(step)\n"
        _ = line.withCString { write(trailFD, $0, strlen($0)) }
    }

    /// 正常进入后台 / 退出：下次启动不弹报告。
    static func markClean() {
        mark(cleanMark)
        UserDefaults.standard.set(true, forKey: backgroundFlagKey)
    }

    /// 回到前台：之后再异常退出才算闪退。
    static func markActive() {
        UserDefaults.standard.set(false, forKey: backgroundFlagKey)
        mark("回到前台")
    }

    static func writeHeader() {
        guard crashFD >= 0, let header else { return }
        _ = write(crashFD, header, strlen(header))
    }

    static func writeSignal(_ number: Int32) {
        guard crashFD >= 0 else { return }
        var buffer: [CChar] = Array("信号 ".utf8CString.dropLast())
        var digits: [CChar] = []
        var value = number
        repeat { digits.insert(CChar(48 + value % 10), at: 0); value /= 10 } while value > 0
        buffer += digits
        buffer.append(10)
        buffer.withUnsafeBufferPointer { _ = write(crashFD, $0.baseAddress, $0.count) }
    }

    static func writeRaw(_ text: String) {
        guard crashFD >= 0 else { return }
        _ = text.withCString { write(crashFD, $0, strlen($0)) }
        fsync(crashFD)
    }
}

struct CrashReportItem: Identifiable {
    let id = UUID()
    let text: String
}

/// 上次异常退出时弹出的报告页：可复制全部内容发给开发者。
struct CrashReportSheet: View {
    let report: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        ReadingNavigationStack {
            ScrollView {
                Text(report)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("上次闪退记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copied ? "已复制" : "复制全部") {
                        UIPasteboard.general.string = report
                        copied = true
                    }
                }
            }
        }
    }
}


/// 后台检查书架更新（其他设置 →「书架更新」→「后台检查」）：系统按使用习惯择机唤醒应用（最快约 30 分钟一次），
/// 查到新章节时可发一条通知。系统决定是否、何时运行，不保证准时。
@MainActor
enum ShelfBackgroundRefresh {
    static let identifier = "com.epiboly.legado.shelfRefresh"
    static var library: BookLibraryModel?
    static var sources: SourceLibraryModel?

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: ShelfUpdateSettings.backgroundKey) }

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            nonisolated(unsafe) let task = task
            MainActor.assumeIsolated { handle(task) }
        }
    }

    static func schedule() {
        guard isEnabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        let minutes = max(ShelfUpdateSettings.current.foregroundIntervalMinutes, 30)
        request.earliestBeginDate = Date(timeIntervalSinceNow: TimeInterval(minutes * 60))
        try? BGTaskScheduler.shared.submit(request)
    }

    private static func handle(_ task: BGTask) {
        schedule()
        guard isEnabled, let library, let sources else {
            task.setTaskCompleted(success: false)
            return
        }
        nonisolated(unsafe) let backgroundTask = task
        let work = Task { @MainActor in
            if !library.hasLoaded { await library.load() }
            if sources.sources.isEmpty { await sources.load() }
            let summary = await library.checkForUpdates(
                sources: sources.sources,
                onlyRead: UserDefaults.standard.bool(forKey: "onlyUpdateRead"),
                quiet: true
            )
            if summary.added > 0, UserDefaults.standard.bool(forKey: ShelfUpdateSettings.notifyKey) {
                await notify(summary)
            }
            backgroundTask.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = {
            work.cancel()
        }
    }

    private static func notify(_ summary: ShelfUpdateSummary) async {
        let content = UNMutableNotificationContent()
        content.title = "书架有更新"
        let names = summary.names.prefix(2).map { "《\($0)》" }.joined(separator: "、")
        content.body = summary.names.count > 2
            ? "\(names)等 \(summary.names.count) 本书共 \(summary.added) 章更新"
            : "\(names)有 \(summary.added) 章更新"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "shelf.update", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// 打开「有更新时通知」时请求通知权限。
    static func requestNotificationPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }
}


/// 从微信、文件等应用「用墨卷阅读打开」的主题文件：外观主题、阅读主题直接导入并使用；
/// 其它种类（标题样式、高亮规则、气泡样式）也直接导入到对应的设置里。
@MainActor
enum ThemeOpenRouter {
    /// 从微信 / 文件 App 打开主题文件：先弹出预览卡片（名字、种类、配色），点「导入并使用」才真正导入。
    @MainActor
    static func presentOpened(_ url: URL, report: @escaping (SourceLibraryModel.Notice) -> Void) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let raw: Data
        let opened: (kind: ThemeFileCodec.Kind?, json: Data)
        do {
            raw = try Data(contentsOf: url)
            let value = try ThemeFileCodec.open(raw)
            opened = (value.kind, value.json)
        } catch {
            report(.init(kind: .error, title: "导入失败", detail: error.localizedDescription))
            return
        }
        guard let kind = opened.kind else {
            report(.init(kind: .error, title: "导入失败", detail: ThemeFileCodec.CodecError.unreadable.localizedDescription))
            return
        }
        let name = url.deletingPathExtension().lastPathComponent
        let appPreview: AppearanceLiveModel.PendingImport? = kind == .appTheme
            ? AppearanceLiveModel.shared.makePending(raw: raw) : nil
        ThemeImportPresenter.present(kind: kind, fileName: name, appPreview: appPreview) {
            // 先把内容写到临时文件：有的导入接口按文件读取，原文件的访问权限这时已经结束。
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            let copy = temp.appendingPathComponent(url.lastPathComponent)
            try? raw.write(to: copy)
            defer { try? FileManager.default.removeItem(at: temp) }
            report(importOpened(copy, raw: raw, json: opened.json, kind: kind))
        }
    }

    @MainActor
    static func importOpened(_ url: URL, raw: Data, json: Data, kind: ThemeFileCodec.Kind) -> SourceLibraryModel.Notice {
        do {
            switch kind {
            case .appTheme:
                let model = AppearanceLiveModel.shared
                model.importTheme(data: raw)
                let text = model.message ?? "已导入外观主题"
                model.message = nil
                let failed = !text.hasPrefix("已导入")
                return .init(kind: failed ? .error : .success, title: failed ? "导入失败" : "外观主题已导入", detail: text)
            case .readerTheme:
                let pack = try ReaderThemeStore.shared.importPack(from: url)
                return .init(kind: .success, title: "阅读主题已导入", detail: "已使用「\(pack.name)」，下次打开书生效")
            case .titleStyle:
                var config = ReaderTitleStyleStore.load()
                try ReaderTitleStyleStore.importFile(url, into: &config)
                ReaderTitleStyleStore.save(config)
                return .init(kind: .success, title: "章节标题样式已导入", detail: "下次打开书生效")
            case .highlightRules:
                let count = try ReaderHighlightStore.shared.importRules(json)
                return .init(kind: count > 0 ? .success : .error, title: "正则高亮规则",
                             detail: count > 0 ? "已导入 \(count) 条规则" : "文件里没有可用的规则")
            case .bubbleStyle:
                let count = try BubbleStyleStore.shared.importStyles(json)
                return .init(kind: .success, title: "段评气泡样式已导入", detail: "已导入 \(count) 个样式")
            }
        } catch {
            return .init(kind: .error, title: "导入失败", detail: error.localizedDescription)
        }
    }
}

/// 用 UIKit 直接弹出半屏预览卡片：不依赖当前在哪个页面、有没有别的弹窗。
@MainActor
enum ThemeImportPresenter {
    static func present(kind: ThemeFileCodec.Kind, fileName: String,
                        appPreview: AppearanceLiveModel.PendingImport?, onConfirm: @escaping () -> Void) {
        guard let presenter = SystemPresenter.topController else { return }
        weak var hostRef: UIViewController?
        let sheet = ThemeOpenPreviewSheet(kind: kind, fileName: fileName, appPreview: appPreview) {
            hostRef?.dismiss(animated: true) { onConfirm() }
        } onCancel: {
            hostRef?.dismiss(animated: true)
        }
        let host = UIHostingController(rootView: sheet)
        hostRef = host
        host.modalPresentationStyle = .pageSheet
        if let controller = host.sheetPresentationController {
            controller.detents = [.medium()]
            controller.prefersGrabberVisible = true
            controller.preferredCornerRadius = 24
        }
        presenter.present(host, animated: true)
    }
}

/// 打开主题文件时的预览：外观主题显示浅色 / 深色配色；其它种类显示种类和文件名。
struct ThemeOpenPreviewSheet: View {
    let kind: ThemeFileCodec.Kind
    let fileName: String
    let appPreview: AppearanceLiveModel.PendingImport?
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        if let appPreview {
            ThemeImportPreviewSheet(pending: appPreview, onConfirm: onConfirm, onCancel: onCancel)
        } else {
            VStack(spacing: 18) {
                Text("导入\(kind.title)").font(.headline).padding(.top, 22)
                Image(systemName: icon)
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.tint)
                    .frame(width: 84, height: 84)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                VStack(spacing: 4) {
                    Text(fileName).font(.title3.weight(.semibold)).lineLimit(2).multilineTextAlignment(.center)
                    Text("导入后可在「\(kind.location)」里查看和修改").font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 24)
                HStack(spacing: 12) {
                    Button(action: onCancel) {
                        Text("取消").frame(maxWidth: .infinity).frame(height: 46)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    Button(action: onConfirm) {
                        Text("导入并使用").fontWeight(.semibold).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(Color.accentColor, in: Capsule())
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 24)
                Spacer(minLength: 0)
            }
        }
    }

    private var icon: String {
        switch kind {
        case .appTheme: "paintpalette"
        case .readerTheme: "book"
        case .titleStyle: "textformat"
        case .highlightRules: "highlighter"
        case .bubbleStyle: "text.bubble"
        }
    }
}


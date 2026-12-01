import SwiftUI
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
                        LegadoCrashLog.mark("回到前台")
                        // 回到前台：距上次检查超过 30 分钟就再查一次更新，追更的书能及时出红点。
                        if !sourceLibrary.sources.isEmpty {
                            Task { await bookLibrary.checkForUpdatesIfStale(sources: sourceLibrary.sources) }
                        }
                    default: break
                    }
                }
                .onOpenURL { url in
                    Task {
                        if url.isFileURL && url.pathExtension.lowercased() == "epub" {
                            let file = LocalBookImportFile(url: url)
                            await bookLibrary.load()
                            await bookLibrary.importPickedLocalFiles([file])
                            sourceLibrary.notice = .init(kind: bookLibrary.errorMessage == nil ? .success : .error,
                                                         title: bookLibrary.errorMessage == nil ? "EPUB 已加入书架" : "导入失败",
                                                         detail: bookLibrary.errorMessage ?? url.lastPathComponent)
                            return
                        }
                        // 主题文件（.mjtheme，或旧版主题 JSON）：直接导入对应的主题，不再被当成书源文件。
                        if url.isFileURL, ThemeFileCodec.recognizes(url) {
                            sourceLibrary.notice = ThemeOpenRouter.importOpened(url)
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
                }
        }
    }
}

final class LegadoAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        LegadoCrashLog.install()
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

    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var crashURL: URL { directory.appendingPathComponent("闪退日志.txt") }
    static var trailURL: URL { directory.appendingPathComponent("运行轨迹.txt") }
    static var previousTrailURL: URL { directory.appendingPathComponent("上次运行轨迹.txt") }
    static let cleanMark = "【正常】"

    /// 上次运行异常退出时的报告（闪退日志 + 最后的运行轨迹），没有则为 nil。
    nonisolated(unsafe) static var pendingReport: String?

    @MainActor static func install() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // 上次的轨迹：最后一行不是「正常」标记，说明是被系统杀掉或闪退。
        let previousTrail = (try? String(contentsOf: trailURL, encoding: .utf8)) ?? ""
        let crashText = (try? String(contentsOf: crashURL, encoding: .utf8)) ?? ""
        try? fm.removeItem(at: previousTrailURL)
        if !previousTrail.isEmpty { try? previousTrail.write(to: previousTrailURL, atomically: true, encoding: .utf8) }
        let lastLine = previousTrail.split(separator: "\n").last.map(String.init) ?? ""
        let abnormal = !previousTrail.isEmpty && !lastLine.contains(cleanMark)
        if !crashText.isEmpty || abnormal {
            let tail = previousTrail.split(separator: "\n").suffix(40).joined(separator: "\n")
            pendingReport = (crashText.isEmpty ? "（没有捕获到信号，可能被系统直接结束）\n" : crashText)
                + "\n—— 上次运行轨迹 ——\n" + tail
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
    static func markClean() { mark(cleanMark) }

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
    static func importOpened(_ url: URL) -> SourceLibraryModel.Notice {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let raw = try Data(contentsOf: url)
            let opened = try ThemeFileCodec.open(raw)
            switch opened.kind {
            case .appTheme:
                let model = AppearanceLiveModel.shared
                model.importTheme(from: url)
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
                let count = try ReaderHighlightStore.shared.importRules(opened.json)
                return .init(kind: count > 0 ? .success : .error, title: "正则高亮规则",
                             detail: count > 0 ? "已导入 \(count) 条规则" : "文件里没有可用的规则")
            case .bubbleStyle:
                let count = try BubbleStyleStore.shared.importStyles(opened.json)
                return .init(kind: .success, title: "段评气泡样式已导入", detail: "已导入 \(count) 个样式")
            case nil:
                throw ThemeFileCodec.CodecError.unreadable
            }
        } catch {
            return .init(kind: .error, title: "导入失败", detail: error.localizedDescription)
        }
    }
}

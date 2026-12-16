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
                    // 冷启动时别的应用送来的文件：应用代理先收下，这里界面准备好后取走导入；
                    // 再扫一遍系统放副本的 Inbox（onOpenURL 和场景代理都没送到时的兜底）。
                    for url in OpenedURLInbox.drain() { await handleOpened(url) }
                    Self.takeSharedPasteboardBook()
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
                    importTrace("前后台 \(phase == .active ? "前台" : phase == .background ? "后台" : "非活跃")")
                    switch phase {
                    case .background:
                        LegadoCrashLog.markClean()
                        ShelfBackgroundRefresh.schedule()
                    case .active:
                        LegadoCrashLog.markActive()
                        // 分享扩展经剪贴板送来的书（签名工具没给 App Group 时）：回到前台就取。
                        Self.takeSharedPasteboardBook()
                        Task { await importDroppedBooks() }
                        // 回到前台：距上次检查超过 30 分钟就再查一次更新，追更的书能及时出红点。
                        if !sourceLibrary.sources.isEmpty {
                            Task { await bookLibrary.checkForUpdatesIfStale(sources: sourceLibrary.sources) }
                        }
                    default: break
                    }
                }
                // 从 Telegram、微信、文件等「用其他应用打开 / 分享」送来的文件和链接：onOpenURL（参考 Yuedu-reader），
                // 再加 Inbox 扫描兜底，按地址去重只导入一次。
                .onOpenURL { url in
                    importTrace("onOpenURL \(url.isFileURL ? url.path : (url.scheme ?? ""))")
                    Task { await handleOpened(url) }
                }
                .onReceive(NotificationCenter.default.publisher(for: OpenedURLInbox.notification)) { _ in
                    Task { for url in OpenedURLInbox.drain() { await handleOpened(url) } }
                }
                // 别的应用送来的文件一律交给现有这个窗口（不另开窗口、不丢掉）。
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .handlesExternalEvents(matching: ["*"])
    }
}


extension LegadoApp {
    /// 看文件开头判断是不是书：EPUB 是 zip 且第一项是 mimetype=application/epub+zip；
    /// MOBI / AZW3 在偏移 60 处是「BOOKMOBI」；别的 zip 里有图片时当成漫画包（cbz）；PDF 以「%PDF-」开头；TXT 按能否解成文字判断。
    nonisolated static func sniffBookKind(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        guard head.count >= 4 else { return nil }
        if LocalBookConversion.isMOBI(header: head) { return "mobi" }
        if LocalPDFArchive.isPDF(header: head) { return "pdf" }
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            if String(decoding: head.prefix(200), as: UTF8.self).contains("application/epub+zip") { return "epub" }
            // 装着音频的 ZIP 是有声书（先看音频，和 Yuedu 一样：有声书包里常夹着封面图）。
            if LocalAudiobook.containsAudio(url) { return "zip" }
            return LocalBookConversion.containsComicImages(url) ? "cbz" : nil
        }
        if let audio = LocalAudiobookSniffer.audioExtension(header: head) { return audio }
        // JSON 电子书（章节正文）：转成 EPUB 导入；书源、规则等配置 JSON 照旧走原来的导入。
        let fileExtension = url.pathExtension.lowercased()
        if fileExtension.isEmpty || fileExtension == "json",
           let first = head.first(where: { ![9, 10, 13, 32, 0xEF, 0xBB, 0xBF].contains($0) }), first == 0x7B || first == 0x5B {
            return JSONBookEPUBConverter.isBook(url) ? "json" : nil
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
    /// · 扩展名不对（Telegram 的缓存名等）按内容判断成 epub / mobi / cbz / pdf / 音频 / json / txt，复制时改成正确扩展名。
    /// 不是书时返回 nil（交给主题 / 书源导入）。调用方在这期间保持安全作用域访问。
    nonisolated static func stageIncomingBook(_ url: URL) -> URL? {
        var staged: URL?
        var coordinationError: NSError?
        // EPUB 有时是「文件夹包」（org.idpf.epub-folder，比如从「图书」导出或在「文件」里解压过的）：
        // 按上传方式读取，系统会先把文件夹打成 zip 再给我们。
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: isDirectory ? [.forUploading] : [],
                                                         error: &coordinationError) { readable in
            let ext = url.pathExtension.lowercased()
            let kind = isDirectory ? (ext == "epub" ? "epub" : nil)
                : (LocalBookService.importableExtensions.contains(ext) ? ext : sniffBookKind(readable))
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
        // 分享扩展「导入墨卷」送来的：文件已在 App Group 的 ShareInbox（或剪贴板），直接扫一遍导入。
        if ["legado", "mojuanimport"].contains(url.scheme?.lowercased() ?? ""), url.host?.lowercased() == "import-shared" {
            importTrace("分享扩展拉起 \(url.query ?? "")")
            Self.takeSharedPasteboardBook()
            await importDroppedBooks()
            return
        }
        guard OpenedURLInbox.claim(url) else { importTrace("重复送达，已在处理"); return }
        // 整个导入期间保持安全作用域访问（原地打开的文件、文件提供方里的文件都需要），导入完才释放。
        // 以前在 if 块里 defer，书源 / 规则文件走到后面的导入时访问权已经释放，「文件」App 里原地打开的书源读不出来。
        let scoped = url.isFileURL && url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if url.isFileURL {
            // 书源、订阅源、净化规则（.json / .txt / 没有扩展名，内容是配置或导入链接）：先认出来，
            // 不能当成 TXT 书或 JSON 电子书导入（以前从微信、Telegram 发来的「书源.txt」变成了一本书）。
            if !ThemeFileCodec.recognizes(url),
               let kind = await Task.detached(priority: .userInitiated, operation: { Self.configurationKind(of: url) }).value {
                importTrace("配置文件 \(url.lastPathComponent)：\(kind)")
                await importConfiguration(kind, fileURL: url)
                Self.discardInboxCopy(url)
                return
            }
            if !ThemeFileCodec.recognizes(url) {
                let staged = await Task.detached(priority: .userInitiated) { Self.stageIncomingBook(url) }.value
                importTrace(staged == nil ? "复制失败 \(url.path)" : "已复制 \(staged!.lastPathComponent)")
                if let staged {
                    await importIncomingBook(staged, original: url)
                    return
                }
                if LocalBookService.importableExtensions.contains(url.pathExtension.lowercased()) {
                    // 明明是书却读不出来（没有权限、文件还没下载完等）：告诉用户，不再悄无声息。
                    importTrace("读取失败 \(url.path)")
                    Self.discardInboxCopy(url)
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
        // 订阅源深链（legado://import/rssSource?src=…、yuedu://rsssource/importonline?src=…）。
        if !url.isFileURL, let link = ImportDeepLink.parse(url.absoluteString), link.kind == "rsssource" {
            await rssLibrary.load()
            await rssLibrary.importText(link.source)
            reportRSSImport()
            return
        }
        if !url.isFileURL, let link = ImportDeepLink.parse(url.absoluteString), link.kind == "replacerule" {
            await replaceRuleLibrary.load()
            await replaceRuleLibrary.importText(link.source)
            forwardReplaceRuleNotice()
            return
        }
        if url.scheme?.lowercased() == "legado", url.path.lowercased() == "/replacerule" {
            await replaceRuleLibrary.load()
            await replaceRuleLibrary.importText(url.absoluteString)
            if let notice = replaceRuleLibrary.notice {
                sourceLibrary.notice = .init(kind: notice.kind == .error ? .error : .success, title: notice.title, detail: notice.detail)
                replaceRuleLibrary.notice = nil
            }
        } else { await sourceLibrary.handleDeepLink(url) }
    }

    /// 文件里装的是哪种配置（在后台线程读：文件可能还在下载，用 NSFileCoordinator 读完整的内容）。
    /// 只看 .json / .txt / 没有扩展名 / 其他纯文本文件；书（EPUB 等）直接返回 nil。
    nonisolated static func configurationKind(of url: URL) -> ImportedConfigurationKind? {
        let ext = url.pathExtension.lowercased()
        guard ["", "json", "txt", "text", "js", "conf", "yuedu", "legado"].contains(ext) else { return nil }
        var result: ImportedConfigurationKind?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            guard (try? readable.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { return }
            result = ImportedConfigurationSniffer.kind(ofFile: readable)
        }
        return result
    }

    /// 把认出来的配置文件交给对应的导入：书源走确认导入页，订阅源 / 净化规则直接合并后提示。
    @MainActor
    func importConfiguration(_ kind: ImportedConfigurationKind, fileURL: URL) async {
        switch kind {
        case .bookSources:
            await sourceLibrary.load()
            // 读进来放到确认导入页（读完后 Inbox 里的副本就可以删了）。
            await sourceLibrary.previewFiles([fileURL])
        case .rssSources:
            await rssLibrary.load()
            await rssLibrary.importFiles([fileURL])
            reportRSSImport()
        case .replaceRules:
            await replaceRuleLibrary.load()
            await replaceRuleLibrary.importFiles([fileURL])
            forwardReplaceRuleNotice()
        case .link(let text):
            if let link = URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""),
               ImportDeepLink.parse(text) != nil {
                await handleOpened(link)
            } else {
                await sourceLibrary.load()
                await sourceLibrary.previewInput(text)
            }
        }
    }

    @MainActor
    private func reportRSSImport() {
        if let message = rssLibrary.errorMessage {
            rssLibrary.errorMessage = nil
            sourceLibrary.notice = .init(kind: .error, title: "订阅源导入失败", detail: message)
        } else {
            sourceLibrary.notice = .init(kind: .success, title: "订阅源已导入", detail: "当前共 \(rssLibrary.sources.count) 个订阅源")
        }
    }

    @MainActor
    private func forwardReplaceRuleNotice() {
        if let notice = replaceRuleLibrary.notice {
            sourceLibrary.notice = .init(kind: notice.kind == .error ? .error : .success, title: notice.title, detail: notice.detail)
            replaceRuleLibrary.notice = nil
        }
    }

    @MainActor
    private func importIncomingBook(_ staged: URL, original: URL) async {
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        await bookLibrary.ensureLoaded()
        bookLibrary.clearError()
        await bookLibrary.importPickedLocalFiles([LocalBookImportFile(url: staged)])
        let failure = bookLibrary.errorMessage
        let failed = failure != nil
        // 只用一个提示说结果（之前书架的「本地书导入失败」弹窗也会再弹一次）。
        bookLibrary.clearError()
        let title = staged.deletingPathExtension().lastPathComponent
        importTrace(failed ? "导入失败 \(failure ?? "")" : "导入成功 \(staged.lastPathComponent)")
        sourceLibrary.notice = .init(kind: failed ? .error : .success,
                                     title: failed ? "导入失败" : "《\(title)》已加入书架",
                                     detail: failure ?? "可以在书架里打开阅读")
        // 系统放进本应用 Inbox 的副本：成功失败都删掉。以前导入失败的副本留在 Inbox 里，
        // 每次打开应用都被重新扫到、再失败、再弹一次提示（别的应用里的原文件不动）。
        Self.discardInboxCopy(original)
    }

    /// 系统「用其他应用打开」时放进本应用的副本（Documents/Inbox、tmp/…-Inbox）删掉；别处的文件不动。
    nonisolated static func discardInboxCopy(_ url: URL) {
        guard url.isFileURL else { return }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let fm = FileManager.default
        var inboxes: [String] = []
        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            inboxes.append(documents.appendingPathComponent("Inbox", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path)
        }
        let tmp = fm.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let parent = (path as NSString).deletingLastPathComponent
        let inTmpInbox = parent.hasPrefix(tmp) && ((parent as NSString).lastPathComponent.hasSuffix("-Inbox")
                                                    || (parent as NSString).lastPathComponent == "Inbox")
        if let shared = sharedInboxURL() {
            inboxes.append(shared.standardizedFileURL.resolvingSymlinksInPath().path)
        }
        if inTmpInbox || inboxes.contains(where: { path.hasPrefix($0 + "/") }) { try? fm.removeItem(at: url) }
    }

    /// 分享扩展和主应用共用的收件夹（App Group，组名运行时从签名里读出，见 AppGroupLocator）；签名没带上 App Group 时为 nil。
    nonisolated static func sharedInboxURL() -> URL? {
        guard let container = AppGroupLocator.container?.url else { return nil }
        return container.appendingPathComponent("ShareInbox", isDirectory: true)
    }

    /// App Group 不可用时分享扩展把书放进剪贴板：取出来写进 Documents/Inbox，交给扫描导入，然后清掉剪贴板。
    @MainActor
    static func takeSharedPasteboardBook() {
        let board = UIPasteboard.general
        guard board.contains(pasteboardTypes: ["com.epiboly.legado.shared-book"]),
              let data = board.data(forPasteboardType: "com.epiboly.legado.shared-book") else { return }
        let nameData = board.data(forPasteboardType: "com.epiboly.legado.shared-book-name") ?? Data()
        var name = String(data: nameData, encoding: .utf8) ?? ""
        if name.isEmpty { name = "分享的书.epub" }
        let fm = FileManager.default
        // 不能写进 Documents/Inbox（系统只允许应用读和删那里，不允许新建，之前就是在这一步失败的），
        // 写到 tmp/mojuan-Inbox：扫描会扫到这个文件夹，导入后会删掉副本。
        let inbox = fm.temporaryDirectory.appendingPathComponent("mojuan-Inbox", isDirectory: true)
        do {
            try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
            let target = inbox.appendingPathComponent(name.replacingOccurrences(of: "/", with: "_"))
            try? fm.removeItem(at: target)
            try data.write(to: target, options: .atomic)
            importTrace("剪贴板取到 \(name)（\(data.count / 1024) KB）")
            board.items = []
        } catch {
            importTrace("剪贴板写入失败 \(name)：\(error.localizedDescription)")
        }
    }

    /// 「墨卷阅读」文件夹里导入失败过的文件（名字 + 大小 + 修改时间）：不再每次打开都重试、弹提示。
    nonisolated static func failedDropKey(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "\(url.lastPathComponent)|\(values?.fileSize ?? 0)|\(Int(values?.contentModificationDate?.timeIntervalSince1970 ?? 0))"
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
    /// 文件夹里能自动导入的书（在后台线程调用）。
    nonisolated static func droppedBookCandidates(in folders: [URL], documents: URL, ownLogs: Set<String>) -> [URL] {
        let fm = FileManager.default
        var candidates: [URL] = []
        for folder in folders {
            guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            // 「墨卷阅读」文件夹本身不自动收 Markdown（导出的书签等也是 .md），ZIP 只收里面有图片的漫画包和有声书包
            // （别的压缩包放在这里不报错）；从别的应用送来的（Inbox、分享）照收。
            let isOwnFolder = folder.standardizedFileURL == documents.standardizedFileURL
            candidates += items.filter {
                let ext = $0.pathExtension.lowercased()
                guard !ownLogs.contains($0.lastPathComponent),
                      !$0.lastPathComponent.contains("闪退日志"), !$0.lastPathComponent.contains("运行轨迹"),
                      (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
                // 别的应用、分享送来的 JSON 电子书也收（书源等配置 JSON 不收）。
                let isJSONBook = !isOwnFolder && ext == "json" && LocalBookConversion.isJSONBook($0)
                guard LocalBookService.importableExtensions.contains(ext) || isJSONBook else { return false }
                guard isOwnFolder else { return true }
                if LocalBookConversion.markdownExtensions.contains(ext) { return false }
                // ZIP 只收漫画包和有声书包。
                if ext == "zip" { return LocalAudiobook.containsAudio($0) || LocalBookConversion.containsComicImages($0) }
                return true
            }
        }
        return candidates
    }

    /// Inbox / 分享收件夹里的配置文件（「墨卷阅读」文件夹本身不扫：那里是用户自己放的文件）。
    nonisolated static func droppedConfigurationFiles(in folders: [URL], documents: URL) -> [(URL, ImportedConfigurationKind)] {
        let fm = FileManager.default
        var result: [(URL, ImportedConfigurationKind)] = []
        for folder in folders where folder.standardizedFileURL != documents.standardizedFileURL {
            guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            for item in items where (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                guard !item.lastPathComponent.contains("闪退日志"), !item.lastPathComponent.contains("运行轨迹"),
                      let kind = configurationKind(of: item) else { continue }
                result.append((item, kind))
            }
        }
        return result
    }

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
        // 分享扩展放进 App Group 的文件。
        if let shared = Self.sharedInboxURL() { folders.append(shared) }
        // 应用自己写的闪退日志、运行轨迹也是 .txt，跳过。
        let ownLogs: Set<String> = [LegadoCrashLog.crashURL.lastPathComponent, LegadoCrashLog.trailURL.lastPathComponent,
                                    LegadoCrashLog.previousTrailURL.lastPathComponent, "闪退日志-已读.txt"]
        // 看 ZIP 里有没有音频 / 图片要读压缩包目录，认 JSON 电子书要把整个 JSON 解析一遍（最大 64 MB）：
        // 放到后台做。以前在主线程上做，每次回到前台扫「墨卷阅读」文件夹时，里面的大压缩包会让界面卡住。
        let scanFolders = folders
        // 别的应用 / 分享扩展送来的书源、订阅源、净化规则（.json / .txt）：交给对应的导入，不当成书。
        let configurations = await Task.detached(priority: .utility) {
            Self.droppedConfigurationFiles(in: scanFolders, documents: documents)
        }.value
        for (url, kind) in configurations where FileManager.default.fileExists(atPath: url.path) {
            guard OpenedURLInbox.claim(url) else { continue }
            importTrace("Inbox 里的配置文件 \(url.lastPathComponent)：\(kind)")
            await importConfiguration(kind, fileURL: url)
            Self.discardInboxCopy(url)
        }
        let configurationPaths = Set(configurations.map { $0.0.standardizedFileURL.path })
        candidates += await Task.detached(priority: .utility) {
            Self.droppedBookCandidates(in: scanFolders, documents: documents, ownLogs: ownLogs)
        }.value.filter { !configurationPaths.contains($0.standardizedFileURL.path) }
        importTrace("扫描 Inbox：\(folders.map { $0.lastPathComponent }.joined(separator: ",")) 找到 \(candidates.count) 个（App Group \(AppGroupLocator.container.map { "可用 " + $0.group } ?? "不可用，签名里有：" + AppGroupLocator.signedGroups().joined(separator: ","))）")
        let busy = candidates.filter { OpenedURLInbox.inFlight.contains($0.standardizedFileURL.path) }
        if !busy.isEmpty {
            // 正在由 onOpenURL 导入的文件先跳过；它要是没导进来（副本还在），过一会儿再扫一次。
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                await importDroppedBooks()
            }
        }
        candidates = candidates.filter { !OpenedURLInbox.inFlight.contains($0.standardizedFileURL.path) }
        let knownFailures = Set(UserDefaults.standard.stringArray(forKey: "importDroppedFailures") ?? [])
        candidates = candidates.filter { !knownFailures.contains(Self.failedDropKey($0)) }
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
        var failures: [String] = []
        for url in candidates {
            guard OpenedURLInbox.claim(url) else { continue }
            bookLibrary.clearError()
            await bookLibrary.importPickedLocalFiles([LocalBookImportFile(url: url)])
            if let message = bookLibrary.errorMessage {
                failures.append(message)
                importTrace("导入失败 \(message)")
                // 失败也只提示这一次：Inbox 里的副本删掉；「墨卷阅读」文件夹里的文件是用户自己放的，不删，记下来不再重试。
                let key = Self.failedDropKey(url)
                Self.discardInboxCopy(url)
                if FileManager.default.fileExists(atPath: url.path) {
                    var stored = UserDefaults.standard.stringArray(forKey: "importDroppedFailures") ?? []
                    stored.append(key)
                    UserDefaults.standard.set(Array(stored.suffix(200)), forKey: "importDroppedFailures")
                }
            } else {
                added.append(url.deletingPathExtension().lastPathComponent)
                // 已复制进书库，移走原文件，避免下次再导入一遍。
                try? fm.removeItem(at: url)
            }
        }
        bookLibrary.clearError()
        if !failures.isEmpty {
            sourceLibrary.notice = .init(kind: .error, title: "导入失败", detail: failures.joined(separator: "\n"))
            return
        }
        guard !added.isEmpty else { return }
        sourceLibrary.notice = .init(kind: .success,
                                     title: added.count == 1 ? "《\(added[0])》已加入书架" : "已加入 \(added.count) 本书",
                                     detail: "可以在书架里打开阅读")
    }
}

/// UIKit 层的场景代理：冷启动（连接参数）和运行中（openURLContexts）送来的文件都记日志并交给导入队列。
final class LegadoSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        let urls = connectionOptions.urlContexts.map(\.url)
        let source = connectionOptions.sourceApplication ?? "?"
        importTrace("场景连接 文件\(urls.count) 个 来自 \(source) 活动\(connectionOptions.userActivities.count) 文档\(connectionOptions.urlContexts.map { $0.options.openInPlace ? "原地" : "副本" }.joined(separator: ","))\(urls.isEmpty ? "" : "：" + urls.map(\.lastPathComponent).joined(separator: ","))")
        if !urls.isEmpty { Task { @MainActor in OpenedURLInbox.post(urls) } }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        let urls = URLContexts.map(\.url)
        importTrace("场景收到文件 \(urls.map(\.lastPathComponent).joined(separator: ","))")
        Task { @MainActor in OpenedURLInbox.post(urls) }
    }
}

final class LegadoAppDelegate: NSObject, UIApplicationDelegate {
    /// 场景配置：每次新建一份（不能读 session.configuration，那会再回调这里、无限递归白屏），
    /// 只挂上自己的场景代理，窗口仍由 SwiftUI 建。场景代理在 UIKit 层直接收文件（和 Origo X 一样），
    /// SwiftUI 的 onOpenURL 没转过来也能导入；两边都到时按地址去重。
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = LegadoSceneDelegate.self
        return configuration
    }

    /// 不再自定义场景代理（和 Yuedu-reader 一样完全交给 SwiftUI，文件走 onOpenURL）；
    /// 系统万一走老的应用级入口送文件，这里也收下。
    func application(_ application: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        importTrace("应用收到文件 \(url.lastPathComponent) 来自 \(options[.sourceApplication] as? String ?? "?")")
        Task { @MainActor in OpenedURLInbox.post([url]) }
        return true
    }

    /// 冷启动时别的应用送来的文件放在场景连接参数里：这里先记下来（不改场景配置，仍交给 SwiftUI），
    /// SwiftUI 的 onOpenURL 万一没转过来，界面准备好后照样导入；两边都送到时按地址去重。
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        LegadoCrashLog.install()
        importTrace("启动参数 \((launchOptions ?? [:]).keys.map(\.rawValue).sorted().joined(separator: ","))")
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
        // 上次运行一直没到前台（系统为后台刷新书架在后台拉起，跑完被回收）也不算：
        // 启动时先记成「后台」，真正回到前台（markActive）才清掉。
        let wasInBackground = UserDefaults.standard.object(forKey: backgroundFlagKey) == nil
            || UserDefaults.standard.bool(forKey: backgroundFlagKey)
        UserDefaults.standard.set(true, forKey: backgroundFlagKey)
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


/// App Group 的实际组名：签名工具常把写死的 group.com.epiboly.legado 换成证书自己的组名（例如 group.xxx.yyy），
/// 写死的名字就打不开共享文件夹。这里在运行时从本程序的签名权限（可执行文件里的代码签名 entitlements）
/// 和 embedded.mobileprovision 里读出实际的 App Group 列表：写死的那个还在就用它，否则用第一个能打开的。
/// 主应用和分享扩展各读各的签名；同一个签名工具给两者配的是同一个组，所以会落到同一个文件夹。
enum AppGroupLocator {
    static let preferred = "group.com.epiboly.legado"

    /// 能用的 App Group 容器；一个都打不开（签名把 App Group 删掉了）时为 nil。
    static let container: (group: String, url: URL)? = {
        var candidates = [preferred]
        for group in signedGroups() where !candidates.contains(group) { candidates.append(group) }
        for group in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
                return (group, url)
            }
        }
        return nil
    }()

    /// 签名里声明的 App Group（代码签名 entitlements 优先，其次描述文件）。
    static func signedGroups() -> [String] {
        var result: [String] = []
        for groups in [codeSignatureGroups(), provisioningGroups()] {
            for group in groups where !result.contains(group) { result.append(group) }
        }
        return result
    }

    private static func groups(in plist: Data) -> [String] {
        guard let object = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil),
              let dictionary = object as? [String: Any] else { return [] }
        let entitlements = (dictionary["Entitlements"] as? [String: Any]) ?? dictionary
        return (entitlements["com.apple.security.application-groups"] as? [String]) ?? []
    }

    /// embedded.mobileprovision 是 CMS 签名包着的 XML plist：取出 <?xml … </plist> 那一段。
    private static func provisioningGroups() -> [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return [] }
        return groups(in: data.subdata(in: start.lowerBound..<end.upperBound))
    }

    /// 可执行文件的 LC_CODE_SIGNATURE → 签名 SuperBlob → entitlements blob（0xfade7171）里的 XML plist。
    private static func codeSignatureGroups() -> [String] {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count > 64 else { return [] }
        func be32(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= data.count else { return nil }
            return data[data.startIndex + offset..<data.startIndex + offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        func le32(_ offset: Int) -> UInt32? { be32(offset).map { $0.byteSwapped } }
        // 胖二进制：挑 arm64 那一片（CPU_TYPE_ARM64 = 0x0100000c），没有就第一片。
        var sliceOffset = 0
        if be32(0) == 0xcafebabe, let count = be32(4) {
            var chosen: Int?
            for index in 0..<Int(min(count, 8)) {
                let entry = 8 + index * 20
                guard let cpu = be32(entry), let offset = be32(entry + 8) else { break }
                if chosen == nil || cpu == 0x0100000c { chosen = Int(offset) }
                if cpu == 0x0100000c { break }
            }
            sliceOffset = chosen ?? 0
        }
        guard le32(sliceOffset) == 0xfeedfacf, let commandCount = le32(sliceOffset + 16) else { return [] }
        var cursor = sliceOffset + 32
        var signature: (offset: Int, size: Int)?
        for _ in 0..<Int(min(commandCount, 4096)) {
            guard let command = le32(cursor), let size = le32(cursor + 4), size >= 8 else { break }
            if command == 0x1d, let offset = le32(cursor + 8), let length = le32(cursor + 12) {
                signature = (sliceOffset + Int(offset), Int(length))
                break
            }
            cursor += Int(size)
        }
        guard let signature, be32(signature.offset) == 0xfade0cc0, let count = be32(signature.offset + 8) else { return [] }
        for index in 0..<Int(min(count, 64)) {
            let entry = signature.offset + 12 + index * 8
            guard let blobOffset = be32(entry + 4) else { break }
            let blob = signature.offset + Int(blobOffset)
            guard be32(blob) == 0xfade7171, let length = be32(blob + 4), length > 8,
                  blob + Int(length) <= data.count else { continue }
            return groups(in: data.subdata(in: data.startIndex + blob + 8..<data.startIndex + blob + Int(length)))
        }
        return []
    }
}

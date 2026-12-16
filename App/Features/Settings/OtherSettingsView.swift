import SwiftUI
import WebKit

struct OtherSettingsView: View {
    @AppStorage("defaultHomePage") private var defaultHomePage = "bookshelf"
    @AppStorage("auto_refresh") private var autoRefresh = true
    @AppStorage(ShelfUpdateSettings.foregroundIntervalKey) private var foregroundMinutes = 30
    @AppStorage(ShelfUpdateSettings.backgroundKey) private var backgroundUpdate = false

    /// 二级菜单入口右侧的一句话概况。
    private var updateSummary: String {
        var parts: [String] = []
        if autoRefresh { parts.append("启动") }
        if foregroundMinutes > 0 { parts.append(foregroundMinutes >= 60 ? "每\(foregroundMinutes / 60)小时" : "每\(foregroundMinutes)分钟") }
        if backgroundUpdate { parts.append("后台") }
        return parts.isEmpty ? "仅手动" : parts.joined(separator: " · ")
    }

    @State private var settings = ApplicationSettingsStore.shared.settings
    @State private var maintenance: Maintenance?
    @State private var isWorking = false
    @State private var message: String?

    private enum Maintenance: String, Identifiable {
        case webCache = "清理网页缓存"
        case database = "整理数据库"
        var id: String { rawValue }
    }

    var body: some View {
        Form {
            Section("启动") {
                Picker("启动页面", selection: $defaultHomePage) {
                    Text("书架").tag("bookshelf")
                    Text("发现").tag("explore")
                    Text("统计").tag("statistics")
                    Text("设置").tag("settings")
                }
            }.readingRowBackground()
            Section {
                NavigationLink {
                    ShelfUpdateSettingsView()
                } label: {
                    HStack {
                        Label("书架更新", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        Text(updateSummary).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }.readingRowBackground()
            Section("网络与存储") {
                NavigationLink {
                    NetworkSettingsView()
                } label: { Label("网络与缓存设置", systemImage: "network") }
                NavigationLink {
                    CacheManagementView()
                } label: { Label("章节缓存管理", systemImage: "internaldrive") }
                Button("清理网页缓存", systemImage: "globe") { maintenance = .webCache }
                Button("整理数据库", systemImage: "externaldrive.badge.checkmark") { maintenance = .database }
            }.readingRowBackground()
            Section {
                Toggle("记录运行日志", isOn: Binding(get: { settings.recordLog }, set: { enabled in
                    var value = ApplicationSettingsStore.shared.settings
                    value.recordLog = enabled
                    do { try ApplicationSettingsStore.shared.save(value); settings = value }
                    catch { message = error.localizedDescription }
                }))
                NavigationLink {
                    DiagnosticLogView()
                } label: { Label("日志与诊断", systemImage: "doc.text.magnifyingglass") }
            } header: { Text("诊断") } footer: {
                Text("日志仅保存在本机，最多保留 500 条。网络日志不记录请求正文与 Header，URL 查询参数和常见凭据会隐藏。")
            }.readingRowBackground()
        }.readingThemedListBackground()
        .navigationTitle("其他设置")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(isWorking)
        .overlay { if isWorking { ProgressView("正在处理…").padding().background { ThemeCardSurface(radius: 12) } } }
        .onAppear { settings = ApplicationSettingsStore.shared.settings }
        .confirmationDialog(maintenance?.rawValue ?? "", isPresented: Binding(
            get: { maintenance != nil }, set: { if !$0 { maintenance = nil } }
        ), titleVisibility: .visible) {
            if let operation = maintenance {
                Button(operation.rawValue) { Task { await perform(operation) } }
            }
            Button("取消", role: .cancel) { maintenance = nil }
        } message: {
            Text(maintenance == .webCache ? "清理网页和图片的临时缓存，保留登录 Cookie、书架和阅读进度。" : "回收数据库中的空闲空间，保留全部书籍、规则和阅读记录。")
        }
        .alert("操作结果", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: { Text(message ?? "") }
    }

    @MainActor private func perform(_ operation: Maintenance) async {
        maintenance = nil
        isWorking = true
        defer { isWorking = false }
        do {
            switch operation {
            case .webCache:
                await WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeOfflineWebApplicationCache], modifiedSince: .distantPast)
                URLCache.shared.removeAllCachedResponses()
            case .database:
                let database = try LegadoDatabase(url: LegadoDatabase.defaultURL())
                try await database.compact()
            }
            DiagnosticLog.shared.record(category: "存储", message: "\(operation.rawValue)完成")
            message = "\(operation.rawValue)完成"
        } catch {
            DiagnosticLog.shared.record(.error, category: "存储", message: error.localizedDescription)
            message = error.localizedDescription
        }
    }
}

struct NetworkSettingsView: View {
    @AppStorage(SourceSwitchOptions.autoChangeKey) private var autoChangeSource = true
    @Environment(\.dismiss) private var dismiss
    @State private var settings = ApplicationSettingsStore.shared.settings
    @State private var errorMessage: String?
    @State private var isSaving = false

    var body: some View {
        Form {
            Section {
                ReadingTextField("留空使用默认浏览器 UA", text: $settings.userAgent, axis: .vertical)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                    .accessibilityLabel("User-Agent")
            } header: { Text("默认 User-Agent") } footer: {
                Text("书源或 RSS 单独设置的 UA 优先于此项。")
            }.readingRowBackground()
            Section {
                TextField("例如 http://127.0.0.1:7890", text: $settings.proxy)
                    .keyboardType(.URL).textInputAutocapitalization(.never).disableAutocorrection(true)
                    .accessibilityLabel("全局代理")
            } header: { Text("全局代理") } footer: {
                Text("支持 HTTP、HTTPS 和 SOCKS5 地址，不含账号密码。书源代理优先于全局代理；使用代理时由代理解析域名。")
            }.readingRowBackground()
            Section {
                TextEditor(text: $settings.hosts)
                    .font(.system(.footnote, design: .monospaced)).frame(minHeight: 130)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                    .accessibilityLabel("Hosts")
            } header: { Text("自定义 Hosts") } footer: {
                Text("每行填写 IP地址 域名，例如 192.168.1.2 books.example.com。支持 IPv4、IPv6 和 # 注释。适用于应用内 HTTP/HTTPS 请求；系统网页、登录网页和系统媒体播放器使用系统网络设置。")
            }.readingRowBackground()
            Section("连接") {
                Picker("请求超时", selection: $settings.timeoutSeconds) {
                    Text("跟随书源").tag(0)
                    ForEach([5, 10, 15, 30, 60, 120, 180, 300], id: \.self) { Text("\($0) 秒").tag($0) }
                }
                Stepper("搜索并发数：\(settings.concurrentSources)", value: $settings.concurrentSources, in: 1...64)
                Toggle("兼容无效证书的书源", isOn: $settings.ignoreCertificateErrors)
                Text("证书兼容开启时允许自签名或过期证书；关闭后由系统验证 HTTPS 证书。")
                    .font(AppFontStyle.footnote.themed).foregroundStyle(.secondary)
            }.readingRowBackground()
            Section {
                Toggle("自动换源", isOn: $autoChangeSource)
                    .accessibilityIdentifier("settings.autoChangeSource")
            } header: { Text("换源") } footer: {
                Text("书架上的书打开时书源已删除或停用、或目录读不出来，自动换到第一个能读的同名书源（换源页打开「校验作者」时还要作者一致），按章节名保持阅读位置。在换源页删掉正在用的书源时总会自动换源。")
            }.readingRowBackground()
            Section("章节缓存") {
                Picker("容量上限", selection: $settings.chapterCacheMB) {
                    ForEach([16, 32, 64, 128, 256, 512, 1024, 2048, 4096], id: \.self) {
                        Text($0 >= 1024 ? "\($0 / 1024) GB" : "\($0) MB").tag($0)
                    }
                }
                Stepper(settings.prefetchChapters == 0 ? "关闭章节预加载" : "预加载 \(settings.prefetchChapters) 章", value: $settings.prefetchChapters, in: 0...20)
                Text("超出上限时清理最久未读取的章节；容量调整在保存时生效。")
                    .font(AppFontStyle.footnote.themed).foregroundStyle(.secondary)
            }.readingRowBackground()
            Section {
                Button("恢复本页默认值") {
                    let recordLog = settings.recordLog
                    settings = .init()
                    settings.recordLog = recordLog
                }
            }.readingRowBackground()
        }.readingThemedListBackground()
        .navigationTitle("网络与缓存")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { Task { await save() } }.disabled(isSaving)
            }
        }
        .disabled(isSaving)
        .alert("保存失败", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    @MainActor private func save() async {
        isSaving = true
        defer { isSaving = false }
        do {
            settings.recordLog = ApplicationSettingsStore.shared.settings.recordLog
            try ApplicationSettingsStore.shared.save(settings)
            try await ChapterContentCache.live().pruneIfNeeded()
            DiagnosticLog.shared.record(category: "设置", message: "网络与缓存设置已保存")
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }
}


/// 其他设置 → 书架更新（二级页面）。
struct ShelfUpdateSettingsView: View {
    @AppStorage("auto_refresh") private var autoRefresh = true
    @AppStorage("onlyUpdateRead") private var onlyUpdateRead = false
    @AppStorage(ShelfUpdateSettings.foregroundIntervalKey) private var foregroundMinutes = 30
    @AppStorage(ShelfUpdateSettings.skipIdleDaysKey) private var skipIdleDays = 0
    @AppStorage(ShelfUpdateSettings.concurrencyKey) private var concurrency = 4
    @AppStorage(ShelfUpdateSettings.backgroundKey) private var backgroundUpdate = false
    @AppStorage(ShelfUpdateSettings.notifyKey) private var notifyUpdates = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Toggle("启动时检查更新", isOn: $autoRefresh)
                Picker("回到前台自动检查", selection: $foregroundMinutes) {
                    Text("关闭").tag(0)
                    Text("每 15 分钟").tag(15)
                    Text("每 30 分钟").tag(30)
                    Text("每 1 小时").tag(60)
                    Text("每 3 小时").tag(180)
                }
            } header: { Text("何时检查") } footer: {
                Text("下拉书架可随时手动检查。")
            }.readingRowBackground()
            Section {
                Toggle("只检查读过的书", isOn: $onlyUpdateRead)
                Picker("跳过长期未读的书", selection: $skipIdleDays) {
                    Text("不跳过").tag(0)
                    Text("30 天没读").tag(30)
                    Text("90 天没读").tag(90)
                    Text("180 天没读").tag(180)
                }
                Picker("同时检查", selection: $concurrency) {
                    Text("2 本").tag(2)
                    Text("4 本").tag(4)
                    Text("8 本").tag(8)
                }
            } header: { Text("检查范围") } footer: {
                Text("单本书可在书架长按面板里关闭更新。书多、书源慢时调小「同时检查」更省电。")
            }.readingRowBackground()
            Section {
                Toggle("后台检查", isOn: Binding(get: { backgroundUpdate }, set: { enabled in
                    backgroundUpdate = enabled
                    if !enabled { notifyUpdates = false }
                    ShelfBackgroundRefresh.schedule()
                }))
                Toggle("有更新时发通知", isOn: Binding(get: { notifyUpdates }, set: { enabled in
                    notifyUpdates = enabled
                    guard enabled else { return }
                    Task {
                        let granted = await ShelfBackgroundRefresh.requestNotificationPermission()
                        if !granted {
                            notifyUpdates = false
                            message = "没有通知权限。请到系统「设置 → 墨卷阅读 → 通知」里允许通知。"
                        }
                    }
                }))
                .disabled(!backgroundUpdate)
            } header: { Text("后台") } footer: {
                Text("后台检查由系统按使用习惯安排，最快约 30 分钟一次，不保证准时；需在系统设置里开启「后台 App 刷新」。")
            }.readingRowBackground()
        }
        .readingThemedListBackground()
        .navigationTitle("书架更新")
        .navigationBarTitleDisplayMode(.inline)
        .alert("提示", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: { Text(message ?? "") }
    }
}

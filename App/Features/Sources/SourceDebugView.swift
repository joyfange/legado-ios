import SwiftUI

@MainActor
final class SourceDebugViewModel: ObservableObject {
    @Published var keyword = ""
    @Published private(set) var isRunning = false
    @Published private(set) var report: BookSourceDebugReport?

    private let debugger: BookSourceDebugger
    private var task: Task<Void, Never>?

    init(debugger: BookSourceDebugger = .init()) {
        self.debugger = debugger
    }

    deinit { task?.cancel() }

    func run(source: BookSource) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        task?.cancel()
        isRunning = true
        report = nil
        task = Task { [debugger] in
            let value = await debugger.run(source: source, keyword: keyword)
            guard !Task.isCancelled else { return }
            report = value
            isRunning = false
        }
    }

    /// 只调试一章正文（阅读页「调试正文」）。
    func runContent(source: BookSource, target: SourceDebugContentTarget) {
        task?.cancel()
        isRunning = true
        report = nil
        task = Task { [debugger] in
            let value = await debugger.runContent(
                source: source, book: target.book, chapter: target.chapter, nextChapterURL: target.nextChapterURL)
            guard !Task.isCancelled else { return }
            report = value
            isRunning = false
        }
    }
}

/// 阅读页「调试正文」要调试的书和章节。
struct SourceDebugContentTarget: Sendable {
    let book: Book
    let chapter: BookChapter
    var nextChapterURL: String?
}

struct SourceDebugView: View {
    let source: BookSource
    /// 有值时只调试这一章正文，不走搜索 → 详情 → 目录。
    let contentTarget: SourceDebugContentTarget?
    @StateObject private var model = SourceDebugViewModel()

    init(source: BookSource, contentTarget: SourceDebugContentTarget? = nil) {
        self.source = source
        self.contentTarget = contentTarget
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                introCard
                if let contentTarget { contentRunCard(contentTarget) } else { runCard }
                if model.isRunning { runningCard }
                if let report = model.report { reportView(report) }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
        }
        .readingCanvas()
        .navigationTitle(contentTarget == nil ? "书源调试" : "调试正文")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard let contentTarget, model.report == nil, !model.isRunning else { return }
            model.runContent(source: source, target: contentTarget)
        }
    }

    private func contentRunCard(_ target: SourceDebugContentTarget) -> some View {
        ReadingCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("本章").font(AppFontStyle.caption.bold().themed).foregroundStyle(.secondary)
                Text(target.chapter.title).font(AppFontStyle.subheadline.weight(.semibold).themed)
                Text(target.chapter.url)
                    .font(AppFontStyle.system(.caption, design: .monospaced).themed)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                Button { model.runContent(source: source, target: target) } label: {
                    Label(model.isRunning ? "正在调试…" : "重新调试本章正文", systemImage: "play.fill")
                        .font(AppFontStyle.headline.themed).frame(maxWidth: .infinity)
                }
                .readingProminentButtonStyle()
                .disabled(model.isRunning)
            }
        }
    }

    private var introCard: some View {
        ReadingCard {
            HStack(spacing: 13) {
                Image(systemName: "stethoscope")
                    .font(AppFontStyle.title2.themed).foregroundStyle(ReadingTheme.coral)
                    .frame(width: 46, height: 46)
                    .background(ReadingTheme.coral.opacity(0.11), in: RoundedRectangle(cornerRadius: 14))
                VStack(alignment: .leading, spacing: 3) {
                    Text(source.bookSourceName).font(AppFontStyle.headline.themed)
                    Text(contentTarget == nil ? "依次验证搜索 → 详情 → 目录 → 第一章正文" : "用当前章节地址验证正文规则")
                        .font(AppFontStyle.caption.themed).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.top, 8)
    }

    private var runCard: some View {
        ReadingCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("样本关键词").font(AppFontStyle.caption.bold().themed).foregroundStyle(.secondary)
                TextField("输入该书源能搜到的书名", text: $model.keyword)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.go)
                    .onSubmit { model.run(source: source) }
                Button { model.run(source: source) } label: {
                    Label(model.isRunning ? "正在调试…" : "运行完整链路", systemImage: "play.fill")
                        .font(AppFontStyle.headline.themed).frame(maxWidth: .infinity)
                }
                .readingProminentButtonStyle()
                .disabled(model.isRunning || model.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var runningCard: some View {
        ReadingCard {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 3) {
                    Text("端到端检查进行中").font(AppFontStyle.subheadline.bold().themed)
                    Text("请求只发送给这个书源，最多读取 5 页目录与正文。")
                        .font(AppFontStyle.caption.themed).foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func reportView(_ report: BookSourceDebugReport) -> some View {
        ReadingCard {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(report.passed ? "完整链路通过" : "发现兼容问题").font(AppFontStyle.headline.themed)
                    Text(report.passed ? "该样本已成功读取到正文" : "展开失败阶段查看规则诊断")
                        .font(AppFontStyle.caption.themed).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: report.passed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(AppFontStyle.title2.themed).foregroundStyle(report.passed ? .green : .orange)
            }
        }
        VStack(spacing: 10) {
            ForEach(report.steps) { step in DebugStepCard(step: step) }
        }
        if let preview = report.contentPreview {
            ReadingCard {
                VStack(alignment: .leading, spacing: 9) {
                    Label(report.sampleChapterTitle ?? "正文样本", systemImage: "text.quote")
                        .font(AppFontStyle.headline.themed)
                    Text(preview).font(AppFontStyle.footnote.themed).foregroundStyle(.secondary).lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

@MainActor
private final class SourceBatchTestModel: ObservableObject {
    enum Status: Equatable {
        case waiting
        case testing
        case passed(Int)
        case failed(String)
    }

    @Published private(set) var statuses: [String: Status] = [:]
    @Published private(set) var completedCount = 0
    @Published private(set) var totalCount = 0
    @Published private(set) var isTesting = false
    @Published var selectedFailedIDs = Set<String>()

    var failedCount: Int {
        statuses.values.reduce(into: 0) { count, status in
            if case .failed = status { count += 1 }
        }
    }

    private let service: BookSearchService
    private var task: Task<Void, Never>?

    init(service: BookSearchService = .init()) {
        self.service = service
    }

    deinit { task?.cancel() }

    func start(sources: [BookSource], keyword: String) {
        stop()
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, !sources.isEmpty else { return }
        statuses = Dictionary(sources.map { ($0.id, Status.waiting) }, uniquingKeysWith: { first, _ in first })
        selectedFailedIDs = []
        completedCount = 0
        totalCount = sources.count
        isTesting = true

        task = Task { [service] in
            for source in sources.prefix(16) { statuses[source.id] = .testing }
            var startedCount = min(16, sources.count)
            for await outcome in service.searchOutcomes(
                keyword: keyword,
                sources: sources,
                maximumConcurrentSources: ApplicationSettingsStore.shared.settings.concurrentSources,
                includeDisabled: true
            ) {
                guard !Task.isCancelled else { return }
                completedCount += 1
                if outcome.books.isEmpty {
                    let message = outcome.diagnostics.first(where: { $0.severity == .error })?.message
                        ?? "没有搜索到结果"
                    statuses[outcome.sourceID] = .failed(message)
                    selectedFailedIDs.insert(outcome.sourceID)
                } else {
                    statuses[outcome.sourceID] = .passed(outcome.books.count)
                }
                if startedCount < sources.count {
                    statuses[sources[startedCount].id] = .testing
                    startedCount += 1
                }
            }
            guard !Task.isCancelled else { return }
            isTesting = false
            task = nil
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        isTesting = false
        for (id, status) in statuses where status == .testing || status == .waiting {
            statuses[id] = .waiting
        }
    }

    func toggleSelection(_ sourceID: String) {
        if !selectedFailedIDs.insert(sourceID).inserted { selectedFailedIDs.remove(sourceID) }
    }
}

struct SourceBatchTestView: View {
    private enum CleanupAction: String, Identifiable {
        case disable
        case delete
        var id: String { rawValue }
    }

    @EnvironmentObject private var library: SourceLibraryModel
    @StateObject private var model = SourceBatchTestModel()
    @AppStorage("sourceTestKeyword") private var keyword = "我的"
    @State private var includesDisabled = false
    @State private var onlyShowsFailed = false
    @State private var cleanupAction: CleanupAction?

    private var testedSources: [BookSource] {
        includesDisabled ? library.sources : library.sources.filter(\.enabled)
    }

    private var visibleSources: [BookSource] {
        guard onlyShowsFailed else { return testedSources }
        return testedSources.filter {
            if case .failed? = model.statuses[$0.id] { return true }
            return false
        }
    }

    var body: some View {
        List {
            Section {
                TextField("校验搜索词", text: $keyword)
                    .textInputAutocapitalization(.never)
                Toggle("包含已停用书源", isOn: $includesDisabled)
                    .disabled(model.isTesting)
                Toggle("只看失败", isOn: $onlyShowsFailed)
            } footer: {
                Text("快速测试以搜索是否能返回结果为准。部分正常书源可能不收录当前关键词，删除前请复核或更换关键词重测。")
            }.readingRowBackground()

            if model.totalCount > 0 {
                Section {
                    ProgressView(value: Double(model.completedCount), total: Double(model.totalCount))
                    HStack {
                        Text("已完成 \(model.completedCount)/\(model.totalCount)")
                        Spacer()
                        Text("失败 \(model.failedCount) · 已选 \(model.selectedFailedIDs.count)")
                            .foregroundStyle(model.failedCount == 0 ? Color.secondary : Color.red)
                    }
                    .font(.subheadline.monospacedDigit())
                }.readingRowBackground()
            }

            Section("书源") {
                ForEach(visibleSources) { source in
                    SourceBatchTestRow(
                        source: source,
                        status: model.statuses[source.id] ?? .waiting,
                        selected: model.selectedFailedIDs.contains(source.id),
                        onToggle: { model.toggleSelection(source.id) }
                    )
                }
            }.readingRowBackground()
        }.readingThemedListBackground()
        .navigationTitle("书源测试")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if model.isTesting {
                    Button("停止", systemImage: "stop.fill") { model.stop() }
                } else {
                    Button("开始", systemImage: "play.fill") {
                        model.start(sources: testedSources, keyword: keyword)
                    }
                    .disabled(testedSources.isEmpty || keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !model.isTesting, !model.selectedFailedIDs.isEmpty {
                HStack {
                    Button("停用所选", systemImage: "pause.circle") { cleanupAction = .disable }
                    Spacer()
                    Button("删除所选", systemImage: "trash", role: .destructive) { cleanupAction = .delete }
                }
                .font(AppFontStyle.subheadline.weight(.semibold).themed)
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
        .alert(item: $cleanupAction) { action in
            Alert(
                title: Text(action == .delete ? "删除失败书源？" : "停用失败书源？"),
                message: Text("将处理已勾选的 \(model.selectedFailedIDs.count) 个书源。搜索不到当前关键词不一定代表书源永久失效。"),
                primaryButton: .destructive(Text(action == .delete ? "删除" : "停用")) {
                    let ids = model.selectedFailedIDs
                    Task {
                        if action == .delete { await library.remove(sourceIDs: ids) }
                        else { await library.setEnabled(false, for: ids) }
                        model.selectedFailedIDs = []
                    }
                },
                secondaryButton: .cancel()
            )
        }
    }
}

private struct SourceBatchTestRow: View {
    let source: BookSource
    let status: SourceBatchTestModel.Status
    let selected: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.bookSourceName).font(AppFontStyle.headline.themed)
                Text(detail).font(AppFontStyle.caption.themed).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            if case .failed = status {
                Button(action: onToggle) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(AppFontStyle.title3.themed)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var detail: String {
        switch status {
        case .waiting: "等待测试"
        case .testing: "正在测试…"
        case .passed(let count): "通过，搜索到 \(count) 条结果"
        case .failed(let message): message
        }
    }

    private var icon: String {
        switch status {
        case .waiting: "clock"
        case .testing: "arrow.triangle.2.circlepath"
        case .passed: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        }
    }

    private var color: Color {
        switch status {
        case .waiting: .secondary
        case .testing: ReadingTheme.accent
        case .passed: .green
        case .failed: .red
        }
    }
}

private struct DebugStepCard: View {
    let step: SourceDebugStep

    var body: some View {
        DisclosureGroup {
            if step.diagnostics.isEmpty {
                Text("该阶段没有规则诊断。")
                    .font(AppFontStyle.caption.themed).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(step.diagnostics) { diagnostic in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(diagnostic.message).font(AppFontStyle.caption.themed)
                            Text(diagnostic.code).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .frame(width: 34, height: 34)
                    .background(color.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(step.stage.title).font(AppFontStyle.subheadline.bold().themed)
                    Text(step.summary).font(AppFontStyle.caption.themed).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                if step.elapsedMilliseconds > 0 {
                    Text("\(step.elapsedMilliseconds) ms")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(14)
        .background { ThemeCardSurface(radius: 17) }
    }

    private var color: Color {
        switch step.status {
        case .passed: .green
        case .warning: .orange
        case .failed: .red
        case .skipped: .secondary
        }
    }

    private var icon: String {
        switch step.status {
        case .passed: "checkmark"
        case .warning: "exclamationmark"
        case .failed: "xmark"
        case .skipped: "forward.end"
        }
    }
}

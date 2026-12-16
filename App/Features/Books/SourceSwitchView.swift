import SwiftUI

@MainActor
final class SourceSwitchViewModel: ObservableObject {
    enum State: Equatable { case idle, searching, ready, empty }

    @Published private(set) var state: State = .idle
    @Published private(set) var candidates: [BookSourceCandidate] = []
    @Published private(set) var switchingID: String?
    @Published private(set) var errorMessage: String?
    /// 「已搜 x / y」：已搜完的书源数、本次要搜的书源数。
    @Published private(set) var searchedCount = 0
    @Published private(set) var totalCount = 0
    @Published var filter = ""
    @Published private(set) var options = SourceSwitchOptions()
    /// 这次是不是临时搜全部书源（分组里没找到时用户点了「搜索全部」）。
    @Published private(set) var searchesAllGroups = false
    /// 改了选项或点了「搜索全部」时加一，重新搜索。
    @Published private(set) var searchRevision = 0
    /// 「载入目录」预先取到的目录 / 取失败的候选。
    @Published private(set) var preloaded: [String: PreloadedSourceTOC] = [:]
    @Published private(set) var preloadFailed: Set<String> = []

    private let book: Book
    var bookName: String { book.name }
    var currentBook: Book { book }
    private let service: BookSourceSwitchService
    private var selectionGeneration = 0
    private var completedRevision: Int?
    private var preloadQueue: [BookSourceCandidate] = []
    private var preloadRequested: Set<String> = []
    private var runningPreloads = 0
    private var preloadTasks: [Task<Void, Never>] = []

    init(
        book: Book,
        service: BookSourceSwitchService = .init(chapterRepository: AppBookChapterRepository.live()),
        candidates: [BookSourceCandidate] = []
    ) {
        self.book = book
        self.service = service
        self.candidates = candidates
        options = SourceSwitchOptions.load()
        state = candidates.isEmpty ? .idle : .ready
        if !candidates.isEmpty { completedRevision = 0 }
    }

    /// 本次搜索用的分组（空 = 全部）。
    var effectiveGroup: String { searchesAllGroups ? "" : options.group }

    var visibleCandidates: [BookSourceCandidate] {
        let query = filter
        return candidates.filter { SourceSwitchMatching.matches($0, filter: query) }
    }

    var offersSearchAll: Bool {
        SourceSwitchMatching.offersSearchAll(group: effectiveGroup, finished: state == .empty, candidateCount: candidates.count)
    }

    func runSearch(sources: [BookSource]) async {
        guard completedRevision != searchRevision else { return }
        let revision = searchRevision
        resetPreloads()
        state = .searching
        candidates = []
        searchedCount = 0
        let group = effectiveGroup
        let scoped = SourceSwitchMatching.sources(sources, inGroup: group)
        totalCount = SourceSwitchMatching.searchableCount(sources, inGroup: group, excludingOrigin: book.origin)
        let stream = await service.candidateProgress(for: book, sources: scoped, checkAuthor: options.checkAuthor)
        for await update in stream {
            guard !Task.isCancelled, revision == searchRevision else { break }
            candidates = update.candidates
            searchedCount = update.searched
            totalCount = update.total
            if options.loadTOC { enqueuePreloads(update.candidates, sources: sources) }
        }
        guard revision == searchRevision else { return }
        guard !Task.isCancelled else {
            // 页面暂时消失（被系统重建等）：下次出现时重新搜。
            state = candidates.isEmpty ? .idle : .ready
            return
        }
        completedRevision = revision
        searchedCount = totalCount
        state = candidates.isEmpty ? .empty : .ready
    }

    func setCheckAuthor(_ value: Bool) {
        guard options.checkAuthor != value else { return }
        options.checkAuthor = value
        options.save()
        restart()
    }

    func setLoadTOC(_ value: Bool, sources: [BookSource]) {
        guard options.loadTOC != value else { return }
        options.loadTOC = value
        options.save()
        if value { enqueuePreloads(candidates, sources: sources) } else { resetPreloads() }
    }

    func setGroup(_ group: String) {
        options.group = group
        options.save()
        searchesAllGroups = false
        restart()
    }

    func searchAllGroups() {
        searchesAllGroups = true
        restart()
    }

    /// 行菜单里停用 / 删除了这个书源：从结果里拿掉它。
    func removeCandidates(origin: String) {
        candidates.removeAll { $0.book.origin == origin }
        if state == .ready, candidates.isEmpty { state = .empty }
    }

    private func restart() {
        selectionGeneration &+= 1
        resetPreloads()
        searchRevision &+= 1
    }

    func select(_ candidate: BookSourceCandidate, sources: [BookSource]) async -> (BookSourceSwitchReport, BookSource)? {
        guard switchingID == nil,
              let source = sources.first(where: { $0.bookSourceUrl == candidate.book.origin }) else { return nil }
        switchingID = candidate.id
        let generation = selectionGeneration
        errorMessage = nil
        defer { switchingID = nil }
        let report = await service.prepareSwitch(
            current: book, candidate: candidate.book, source: source, preloaded: preloaded[candidate.id]
        )
        guard generation == selectionGeneration, !Task.isCancelled else { return nil }
        guard let report else {
            errorMessage = "候选书源无法读取目录或当前章节正文，请选择其他书源。已保留当前书源和阅读位置。"
            return nil
        }
        return (report, source)
    }

    func clearError() { errorMessage = nil }

    func cancelSelection() {
        selectionGeneration &+= 1
        resetPreloads()
    }

    // MARK: 载入目录

    private func enqueuePreloads(_ list: [BookSourceCandidate], sources: [BookSource]) {
        for candidate in list where preloadRequested.insert(candidate.id).inserted {
            preloadQueue.append(candidate)
        }
        pumpPreloads(sources: sources)
    }

    private func pumpPreloads(sources: [BookSource]) {
        while runningPreloads < 3, !preloadQueue.isEmpty {
            let candidate = preloadQueue.removeFirst()
            guard let source = sources.first(where: { $0.bookSourceUrl == candidate.book.origin }) else { continue }
            runningPreloads += 1
            let revision = searchRevision
            let service = self.service
            let task = Task { [weak self] in
                let toc = await service.preloadTOC(candidate: candidate.book, source: source)
                guard let self, revision == self.searchRevision, !Task.isCancelled else { return }
                self.runningPreloads = max(self.runningPreloads - 1, 0)
                if let toc {
                    self.preloaded[candidate.id] = toc
                } else {
                    self.preloadFailed.insert(candidate.id)
                }
                self.pumpPreloads(sources: sources)
            }
            preloadTasks.append(task)
        }
    }

    private func resetPreloads() {
        preloadTasks.forEach { $0.cancel() }
        preloadTasks = []
        preloadQueue = []
        preloadRequested = []
        runningPreloads = 0
        preloaded = [:]
        preloadFailed = []
    }
}

struct SourceSwitchView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: SourceSwitchViewModel
    let sources: [BookSource]
    /// 书源库：行菜单的置顶 / 置底 / 编辑 / 停用 / 删除用它（不传时不显示这些操作）。
    let sourceLibrary: SourceLibraryModel?
    /// 在换源页里删掉了当前正在用的书源（阅读页据此自动换源）。
    let onDeletedCurrent: (@MainActor () -> Void)?
    let onSwitched: @MainActor (BookSourceSwitchReport, BookSource) -> Void
    @State private var editingSource: BookSource?
    @State private var pendingDeletion: BookSource?

    init(
        book: Book,
        sources: [BookSource],
        demoCandidates: [BookSourceCandidate] = [],
        sourceLibrary: SourceLibraryModel? = nil,
        onDeletedCurrent: (@MainActor () -> Void)? = nil,
        onSwitched: @escaping @MainActor (BookSourceSwitchReport, BookSource) -> Void
    ) {
        self.sources = sources
        self.sourceLibrary = sourceLibrary
        self.onDeletedCurrent = onDeletedCurrent
        self.onSwitched = onSwitched
        _model = StateObject(wrappedValue: SourceSwitchViewModel(book: book, candidates: demoCandidates))
    }

    /// 书源库里最新的书源（行菜单改过之后）。
    private var liveSources: [BookSource] { sourceLibrary?.sources ?? sources }

    private var groups: [String] {
        if let sourceLibrary { return sourceLibrary.groups }
        var seen = Set<String>()
        return liveSources.flatMap(\.groups).filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var currentSource: BookSource? {
        liveSources.first { $0.bookSourceUrl == model.currentBook.origin }
    }

    var body: some View {
        List {
            currentSection
            Section {
                TextField("筛选书源名或最新章节", text: $model.filter)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("sourceSwitch.filter")
                progressRow
            }
            .readingRowBackground()
            resultsSection
        }
        .readingThemedListBackground()
        .listStyle(.insetGrouped)
        .readingScrollContentBackgroundHidden()
        .background(Color.clear)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .readingCanvas()
        .navigationTitle("为《\(model.bookName)》换源")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .primaryAction) { optionsMenu }
        }
        .task(id: model.searchRevision) { await model.runSearch(sources: liveSources) }
        .onDisappear { model.cancelSelection() }
        .alert("换源失败", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.clearError() } }
        )) {
            Button("好") { model.clearError() }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .confirmationDialog(
            "删除书源「\(pendingDeletion?.bookSourceName ?? "")」？",
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let source = pendingDeletion { delete(source) }
                pendingDeletion = nil
            }
            Button("取消", role: .cancel) { pendingDeletion = nil }
        } message: {
            Text(pendingDeletion?.bookSourceUrl == model.currentBook.origin
                 ? "这是当前正在使用的书源，删除后会自动换到其他书源。" : "删除后不可恢复。")
        }
        .sheet(item: $editingSource) { source in
            if let sourceLibrary {
                SourceEditorView(source: source).environmentObject(sourceLibrary)
            }
        }
    }

    // MARK: 当前来源

    private var currentSection: some View {
        Section("当前来源") {
            HStack(spacing: 13) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(ReadingTheme.accent)
                    .frame(width: 42, height: 42)
                    .background(ReadingTheme.accentSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.currentBook.originName.isEmpty ? (currentSource?.bookSourceName ?? "未知书源") : model.currentBook.originName)
                        .font(AppFontStyle.headline.themed).foregroundStyle(.primary)
                    if let latest = model.currentBook.latestChapterTitle, !latest.isEmpty {
                        Text("最新：\(latest)").font(AppFontStyle.caption.themed).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if currentSource == nil {
                        Text("书源已删除").font(AppFontStyle.caption.themed).foregroundStyle(.red)
                    } else if currentSource?.enabled == false {
                        Text("书源已停用").font(AppFontStyle.caption.themed).foregroundStyle(.orange)
                    }
                }
                Spacer()
            }
            .padding(.vertical, 5)
            .contextMenu {
                if let source = currentSource { sourceMenu(source) }
            }
            .accessibilityIdentifier("sourceSwitch.current")
        }
        .readingRowBackground()
    }

    @ViewBuilder private var progressRow: some View {
        if model.state == .searching || model.totalCount > 0 {
            HStack(spacing: 10) {
                if model.state == .searching { ProgressView() }
                Text(model.state == .searching
                     ? "已搜 \(model.searchedCount) / \(model.totalCount)，可直接选择已找到的结果"
                     : "已搜 \(model.searchedCount) / \(model.totalCount)")
                    .font(AppFontStyle.caption.themed.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if !model.effectiveGroup.isEmpty {
                    Text("分组：\(model.effectiveGroup)").font(AppFontStyle.caption.themed).foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("sourceSwitch.progress")
        }
    }

    @ViewBuilder private var resultsSection: some View {
        let visible = model.visibleCandidates
        if model.state == .empty || (model.state == .ready && model.candidates.isEmpty) {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath").font(.title2).foregroundStyle(.secondary)
                    Text(model.offersSearchAll ? "分组「\(model.effectiveGroup)」里没有找到" : "没有可用换源")
                        .font(AppFontStyle.headline.themed)
                    Text(model.options.checkAuthor
                         ? "仅显示书名和作者一致的候选。可以关掉「校验作者」再试。"
                         : "仅显示书名一致的候选，并优先匹配作者。请确认其他书源已启用且支持搜索。")
                        .font(AppFontStyle.caption.themed).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if model.offersSearchAll {
                        Button("搜索全部书源") { model.searchAllGroups() }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("sourceSwitch.searchAll")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .readingRowBackground()
        } else if model.candidates.isEmpty {
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在从其他书源查找同名作品…").foregroundStyle(.secondary)
                }
            }
            .readingRowBackground()
        } else {
            let title: String = visible.count == model.candidates.count
                ? "可换书源（\(visible.count)）"
                : "筛选结果（\(visible.count) / \(model.candidates.count)）"
            Section(title) {
                ForEach(visible) { candidate in candidateRow(candidate) }
            }
            .readingRowBackground()
        }
    }

    // MARK: 选项

    private var optionsMenu: some View {
        Menu {
            Toggle("校验作者", isOn: Binding(get: { model.options.checkAuthor }, set: { model.setCheckAuthor($0) }))
            Toggle("载入目录", isOn: Binding(get: { model.options.loadTOC }, set: { model.setLoadTOC($0, sources: liveSources) }))
            Menu("按分组搜索") {
                Button {
                    model.setGroup("")
                } label: {
                    if model.options.group.isEmpty { Label("全部书源", systemImage: "checkmark") } else { Text("全部书源") }
                }
                ForEach(groups, id: \.self) { group in
                    Button {
                        model.setGroup(group)
                    } label: {
                        if model.options.group == group { Label(group, systemImage: "checkmark") } else { Text(group) }
                    }
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .accessibilityLabel("换源选项")
        .accessibilityIdentifier("sourceSwitch.options")
    }

    // MARK: 行

    @ViewBuilder private func sourceMenu(_ source: BookSource) -> some View {
        if sourceLibrary != nil {
            Button { moveToEdge(source, top: true) } label: { Label("置顶", systemImage: "arrow.up.to.line") }
            Button { moveToEdge(source, top: false) } label: { Label("置底", systemImage: "arrow.down.to.line") }
            Button { editingSource = source } label: { Label("编辑书源", systemImage: "square.and.pencil") }
            if source.enabled {
                Button { disable(source) } label: { Label("停用书源", systemImage: "pause.circle") }
            }
            Button(role: .destructive) { pendingDeletion = source } label: { Label("删除书源", systemImage: "trash") }
        }
    }

    private func moveToEdge(_ source: BookSource, top: Bool) {
        guard let sourceLibrary else { return }
        Task { await sourceLibrary.moveToEdge(source.id, top: top) }
    }

    private func disable(_ source: BookSource) {
        guard let sourceLibrary else { return }
        model.removeCandidates(origin: source.bookSourceUrl)
        Task { await sourceLibrary.setEnabled(false, for: source.id) }
    }

    private func delete(_ source: BookSource) {
        guard let sourceLibrary else { return }
        let isCurrent = source.bookSourceUrl == model.currentBook.origin
        model.removeCandidates(origin: source.bookSourceUrl)
        let onDeletedCurrent = self.onDeletedCurrent
        Task {
            await sourceLibrary.remove(sourceIDs: [source.id])
            guard isCurrent, !sourceLibrary.sources.contains(where: { $0.id == source.id }) else { return }
            dismiss()
            onDeletedCurrent?()
        }
    }

    private func candidateRow(_ candidate: BookSourceCandidate) -> some View {
        Button {
            Task {
                if let (report, source) = await model.select(candidate, sources: liveSources) {
                    onSwitched(report, source)
                    dismiss()
                }
            }
        } label: {
            HStack(spacing: 13) {
                Image(systemName: "network")
                    .foregroundStyle(ReadingTheme.accent)
                    .frame(width: 42, height: 42)
                    .background(ReadingTheme.accentSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(candidate.book.originName).font(AppFontStyle.headline.themed).foregroundStyle(.primary)
                        if let ms = candidate.respondMs {
                            Text("\(ms) ms")
                                .font(AppFontStyle.caption2.themed.monospacedDigit())
                                .foregroundStyle(ms > 3_000 ? Color.orange : Color.secondary)
                        }
                    }
                    Text(candidate.book.author.isEmpty ? "作者信息缺失" : candidate.book.author)
                        .font(AppFontStyle.subheadline.themed).foregroundStyle(.secondary)
                    candidateDetail(candidate)
                }
                Spacer()
                if model.switchingID == candidate.id {
                    ProgressView()
                } else {
                    Image(systemName: "arrow.right.circle.fill").foregroundStyle(ReadingTheme.coral)
                }
            }
            .padding(.vertical, 5)
        }
        .disabled(model.switchingID != nil)
        .contextMenu {
            if let source = liveSources.first(where: { $0.bookSourceUrl == candidate.book.origin }) { sourceMenu(source) }
        }
        .accessibilityIdentifier("sourceSwitch.candidate.\(candidate.id)")
    }

    @ViewBuilder private func candidateDetail(_ candidate: BookSourceCandidate) -> some View {
        if model.switchingID == candidate.id {
            Text("正在验证目录和正文…").font(AppFontStyle.caption.themed).foregroundStyle(.secondary)
        } else if let toc = model.preloaded[candidate.id] {
            Text("共 \(toc.readableCount) 章 · 最新：\(toc.latestChapterTitle ?? candidate.book.latestChapterTitle ?? "未知")")
                .font(AppFontStyle.caption.themed).foregroundStyle(.secondary).lineLimit(1)
        } else if model.preloadFailed.contains(candidate.id) {
            Text("目录加载失败").font(AppFontStyle.caption.themed).foregroundStyle(.orange)
        } else if let latest = candidate.book.latestChapterTitle, !latest.isEmpty {
            Text("最新：\(latest)").font(AppFontStyle.caption.themed).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

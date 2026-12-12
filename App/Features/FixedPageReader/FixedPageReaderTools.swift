import AVFoundation
import SwiftUI
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

// MARK: - 固定页阅读器的墨卷工具：朗读（PDF 文字层）、全书搜索、书签
//
// 这些是墨卷文字阅读页（EPUB）工具栏里有、对漫画和 PDF 也有意义的功能，用的是墨卷现有的朗读控制器、书签和面板样式。

// MARK: 朗读

/// PDF 有文字层时一页一页地朗读：用墨卷的朗读控制器（系统语音或在线朗读源，跟着全局 / 本书设置），
/// 读完一页翻到下一页接着读，没有文字的页（插图、扫描页）跳过。锁屏、耳机的上一曲 / 下一曲是上一页 / 下一页。
/// 关掉阅读页时停止。
@MainActor
final class FixedPageSpeechSession: ObservableObject {
    /// 正在读的页（从 0 开始）。
    @Published private(set) var page = 0
    /// 朗读控制器现在是这本书在用。
    @Published private(set) var ownsSpeech = false

    /// 读到了另一页：阅读器翻过去。
    var onShowPage: (@MainActor (Int) -> Void)?
    var onNotice: (@MainActor (String) -> Void)?

    private let speech = ReaderSpeechController.shared
    private var fileURL: URL?
    private var pageCount = 0
    private var book: Book?
    private var pageTitle: (@MainActor (Int) -> String)?
    private var engines: [HttpTTS]?
    private var generation = 0
    /// 一直找不到文字时最多往后找多少页。
    static let maxBlankPagesSkipped = 30

    func start(book: Book, fileURL: URL, page: Int, pageCount: Int, pageTitle: @escaping @MainActor (Int) -> String) {
        // 别的书在朗读（包括关掉阅读页后在后台读的）：先停掉它，那本书的进度由它自己存好。
        if speech.isActive {
            speech.stop()
            ReadAloudSession.shared.cancelSleepTimer()
        }
        self.book = book
        self.fileURL = fileURL
        self.pageCount = pageCount
        self.pageTitle = pageTitle
        ownsSpeech = true
        let session = ReadAloudSession.shared
        // 一页读完时由这里接着读下一页（不让朗读会话去取「下一章」）。
        session.readerFinishHandler = { [weak self] in
            guard let self, self.ownsSpeech else { return false }
            self.speak(from: self.page + 1, direction: 1)
            return true
        }
        speech.onNextChapter = { [weak self] in
            guard let self else { return }
            self.speak(from: self.page + 1, direction: 1)
        }
        speech.onPreviousChapter = { [weak self] in
            guard let self else { return }
            self.speak(from: self.page - 1, direction: -1)
        }
        speech.onRemoteStop = { [weak self] in self?.release() }
        speech.onSpokenRange = nil
        speak(from: page, direction: 1)
    }

    /// 停止朗读（只停这本书自己开始的朗读）。
    func stop() {
        guard ownsSpeech else { return }
        generation &+= 1
        speech.stop()
        release()
    }

    private func release() {
        guard ownsSpeech else { return }
        ownsSpeech = false
        generation &+= 1
        let session = ReadAloudSession.shared
        session.readerFinishHandler = nil
        speech.onNextChapter = nil
        speech.onPreviousChapter = nil
        speech.onRemoteStop = nil
    }

    /// 从 `start` 页开始，按 `direction` 找第一页有文字的页来读。
    private func speak(from start: Int, direction: Int) {
        guard ownsSpeech, let fileURL else { return }
        generation &+= 1
        let token = generation
        let count = pageCount
        Task { @MainActor [weak self] in
            var target = start
            var text: String?
            var tried = 0
            while target >= 0, target < count, tried < Self.maxBlankPagesSkipped {
                let pageText = await PDFPageRasterizer.shared.pageText(fileURL: fileURL, page: target) ?? ""
                if !pageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = pageText
                    break
                }
                target += direction >= 0 ? 1 : -1
                tried += 1
            }
            guard let self, self.ownsSpeech, self.generation == token else { return }
            guard let text else {
                let reachedEnd = target >= count || target < 0
                self.onNotice?(reachedEnd ? (direction >= 0 ? "已经读到最后一页" : "已经是第一页") : "后面的页没有可朗读的文字")
                self.stop()
                return
            }
            await self.loadEnginesIfNeeded()
            guard self.ownsSpeech, self.generation == token else { return }
            self.page = target
            self.onShowPage?(target)
            self.play(text, page: target)
        }
    }

    private func play(_ text: String, page: Int) {
        let defaults = UserDefaults.standard
        speech.configure(
            followsSystemRate: defaults.object(forKey: "ttsFollowSys") as? Bool ?? false,
            speechRate: defaults.object(forKey: "ttsSpeechRate") as? Int ?? 5,
            readByPage: false,
            streamsHTTPAudio: defaults.object(forKey: "streamReadAloudAudio") as? Bool ?? true,
            voiceIdentifier: defaults.string(forKey: "systemTtsVoice") ?? "",
            ignoresAudioFocus: defaults.bool(forKey: "ignoreAudioFocus"),
            pausesForPhoneCalls: defaults.bool(forKey: "pauseReadAloudWhilePhoneCalls"),
            mediaButtonPerNext: defaults.bool(forKey: "mediaButtonPerNext"),
            bookName: book?.name ?? "",
            chapterTitle: pageTitle?(page) ?? "第 \(page + 1) 页",
            author: book?.author ?? ""
        )
        if let engine = selectedEngine {
            speech.speakHTTP(engine: engine, text: text, continuesAcrossChapters: true)
        } else {
            speech.speak(text, continuesAcrossChapters: true)
        }
    }

    /// 本书单独选的朗读引擎，否则全局的；是系统语音或找不到时为 nil。
    private var selectedEngine: HttpTTS? {
        let value = book?.readConfig?.ttsEngine ?? (UserDefaults.standard.string(forKey: "appTtsEngine") ?? "")
        guard let id = Int64(value) else { return nil }
        return engines?.first { $0.id == id }
    }

    /// 在线朗读源（和文字阅读页一样从数据库读，只读不写）。
    private func loadEnginesIfNeeded() async {
        guard engines == nil else { return }
        let value = book?.readConfig?.ttsEngine ?? (UserDefaults.standard.string(forKey: "appTtsEngine") ?? "")
        guard Int64(value) != nil else {
            engines = []
            return
        }
        var values: [HttpTTS] = []
        if let database = try? LegadoDatabase(url: LegadoDatabase.defaultURL()) {
            let repository = SQLiteConfigurationRepository(database: database)
            values = (try? await repository.loadHttpTTS()) ?? []
        }
        values = HttpTTSLibraryModel.upgradingBundledPresets(values)
        if values.isEmpty,
           let url = Bundle.main.url(forResource: "httpTTS", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let defaults = try? JSONDecoder().decode([HttpTTS].self, from: data) {
            values = defaults
        }
        engines = values
    }
}

/// 朗读时浮在底部的小胶囊：正在读第几页、暂停 / 继续、停止。
struct FixedPageSpeechCapsule: View {
    let page: Int
    let isPaused: Bool
    /// 菜单开着时往上让出底栏。
    let raised: Bool
    let onTogglePause: () -> Void
    let onStop: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 12) {
                Image(systemName: isPaused ? "speaker.wave.2" : "waveform")
                    .font(.system(size: 15, weight: .medium))
                Text("朗读第 \(page + 1) 页")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Button(action: onTogglePause) {
                    Image(systemName: isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPaused ? "继续朗读" : "暂停朗读")
                Button(action: onStop) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止朗读")
            }
            .foregroundStyle(Color.primary)
            .padding(.leading, 16)
            .padding(.trailing, 6)
            .frame(minHeight: 44)
            .background {
                AppGlassSurface(shape: Capsule(), tint: .black, tintOpacity: 0.32, reduceTransparency: reduceTransparency)
            }
            .environment(\.colorScheme, .dark)
            .padding(.bottom, raised ? 150 : 20)
        }
        .animation(.easeOut(duration: 0.2), value: raised)
    }
}

// MARK: 全书搜索（PDF 文字层）

struct FixedPageSearchView: View {
    let fileURL: URL
    let onSelect: (Int) -> Void
    let onClose: () -> Void

    @State private var query = ""
    @State private var hits: [LocalPDFArchive.SearchHit] = []
    @State private var isSearching = false
    @State private var searchedQuery = ""
    @State private var task: Task<Void, Never>?

    /// 最多显示这么多处。
    static let limit = 300

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                        TextField("输入关键字，在整本 PDF 里查找", text: $query)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .submitLabel(.search)
                            .onSubmit(runSearch)
                        if !query.isEmpty {
                            Button {
                                query = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清空")
                        }
                    }
                }
                if !searchedQuery.isEmpty {
                    Section {
                        ForEach(hits, id: \.self) { hit in
                            Button {
                                onSelect(hit.page)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("第 \(hit.page + 1) 页")
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                    snippet(hit)
                                        .font(.subheadline)
                                        .foregroundColor(.primary)
                                        .lineLimit(3)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    } footer: {
                        Text(footerText)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onClose)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("搜索", action: runSearch)
                        .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onDisappear { task?.cancel() }
    }

    private var footerText: String {
        if isSearching { return "正在搜索…" }
        if hits.isEmpty { return "没有找到「\(searchedQuery)」" }
        return "共 \(hits.count) 处" + (hits.count >= Self.limit ? "（只显示前 \(Self.limit) 处）" : "")
    }

    private func runSearch() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        task?.cancel()
        searchedQuery = text
        isSearching = true
        hits = []
        let fileURL = fileURL
        task = Task { @MainActor in
            let found = await PDFPageRasterizer.shared.search(text, fileURL: fileURL, limit: Self.limit)
            guard !Task.isCancelled else { return }
            hits = found
            isSearching = false
        }
    }

    private func snippet(_ hit: LocalPDFArchive.SearchHit) -> Text {
        let value = hit.snippet as NSString
        guard NSMaxRange(hit.match) <= value.length else { return Text(hit.snippet) }
        return Text(value.substring(to: hit.match.location))
            + Text(value.substring(with: hit.match)).bold().foregroundColor(ReadingTheme.accent)
            + Text(value.substring(from: NSMaxRange(hit.match)))
    }
}

// MARK: 书签列表

struct FixedPageBookmarksView: View {
    let book: Book
    let totalPages: Int
    let onSelect: (Int) -> Void
    let onClose: () -> Void
    @EnvironmentObject private var activity: ReadingActivityModel

    var body: some View {
        ReadingNavigationStack {
            Group {
                let bookmarks = activity.bookmarks(for: book)
                if bookmarks.isEmpty {
                    ReadingUnavailableView(
                        "本书还没有书签",
                        systemImage: "bookmark",
                        description: Text("轻点右上角封面，选「添加书签」记下当前页。")
                    )
                } else {
                    List(bookmarks) { bookmark in
                        Button {
                            onSelect(min(max(bookmark.chapterIndex, 0), max(totalPages - 1, 0)))
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(bookmark.chapterName.isEmpty ? "第 \(bookmark.chapterIndex + 1) 页" : bookmark.chapterName)
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                if !bookmark.bookText.isEmpty {
                                    Text(bookmark.bookText)
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .lineLimit(3)
                                }
                                Text("第 \(bookmark.chapterIndex + 1) 页")
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) { Task { await activity.removeBookmark(bookmark) } }
                        }
                    }
                }
            }
            .navigationTitle("书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭", action: onClose) } }
        }
    }
}

import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

@MainActor
private final class CacheManagementModel: ObservableObject {
    @Published private(set) var entries = 0
    @Published private(set) var bytes = 0
    @Published private(set) var isWorking = false
    @Published var errorMessage: String?
    @Published private(set) var books: [BookUsage] = []

    struct BookUsage: Identifiable {
        var id: String { bookURL }
        let bookURL: String
        let name: String
        let author: String
        let entries: Int
        let bytes: Int
    }

    fileprivate let cache: ChapterContentCache

    init(cache: ChapterContentCache = .live()) { self.cache = cache }

    func load(library: [Book] = []) async {
        do {
            let statistics = try await cache.statistics()
            entries = statistics.entries
            bytes = statistics.bytes
            let usage = try await cache.cachedUsage(bookURLs: library.map(\.bookUrl))
            books = library.compactMap { book in
                guard let value = usage[book.bookUrl] else { return nil }
                return BookUsage(bookURL: book.bookUrl, name: book.name, author: book.author,
                                 entries: value.entries, bytes: value.bytes)
            }.sorted { $0.bytes > $1.bytes }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clear() async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await cache.removeAll()
            entries = 0
            bytes = 0
            books = []
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

extension CacheManagementModel {
    func clear(book: BookUsage, library: [Book]) async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await cache.remove(bookURL: book.bookURL)
        } catch {
            errorMessage = error.localizedDescription
        }
        await load(library: library)
    }
}

struct CacheManagementView: View {
    @StateObject private var model = CacheManagementModel()
    @EnvironmentObject private var library: BookLibraryModel

    var body: some View {
        List {
            Section("章节正文") {
                ReadingLabeledContent("已缓存章节", value: "\(model.entries)")
                ReadingLabeledContent("占用空间", value: ByteCountFormatter.string(fromByteCount: Int64(model.bytes), countStyle: .file))
                Text("阅读网络章节后自动落盘，预加载数量可配置。缓存上限可在“其他设置 → 网络与缓存设置”调整，超限时优先清理最久未读取的章节。")
                    .font(AppFontStyle.footnote.themed).foregroundStyle(.secondary)
            }.readingRowBackground()
            if !model.books.isEmpty {
                Section {
                    ForEach(model.books) { item in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).font(AppFontStyle.subheadline.weight(.medium).themed).lineLimit(1)
                                Text("\(item.entries) 章 · \(ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))")
                                    .font(AppFontStyle.caption.themed).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button("清理") {
                                Task { await model.clear(book: item, library: library.books) }
                            }
                            .font(AppFontStyle.footnote.weight(.medium).themed)
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .disabled(model.isWorking)
                        }
                    }
                } header: {
                    Text("按书查看")
                } footer: {
                    Text("按占用空间从大到小排列；清理后再读会重新下载。")
                }
                .readingRowBackground()
            }
            Section {
                Button("清空章节缓存", systemImage: "trash", role: .destructive) {
                    Task { await model.clear() }
                }
                .disabled(model.entries == 0 || model.isWorking)
            }.readingRowBackground()
        }.readingThemedListBackground()
        .navigationTitle("缓存管理")
        .task { await model.load(library: library.books) }
        .overlay { if model.isWorking { ProgressView() } }
        .alert("缓存操作失败", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "未知错误")
        }
    }
}

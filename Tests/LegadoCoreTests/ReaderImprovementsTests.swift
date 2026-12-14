import Foundation
import Testing
import ZIPFoundation
@testable import LegadoCore

/// 本轮阅读改进：本地书身份（同名同作者并存）、PDF 位图上限、固定页点击区域、有声书播放模式 / 片头片尾 / 书签、TXT 全书搜索。
struct ReaderImprovementsTests {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func isZero(_ credits: (opening: Int, closing: Int)) -> Bool {
        credits.opening == 0 && credits.closing == 0
    }

    private func target(chapterIndex: Int, positionMs: Int, chapterCount: Int) -> [Int] {
        let value = LocalAudiobook.bookmarkTarget(chapterIndex: chapterIndex, positionMs: positionMs, chapterCount: chapterCount)
        return [value.chapter, value.positionMs]
    }

    private func scratchDefaults() -> (UserDefaults, String) {
        let suite = "reader-improvements-" + UUID().uuidString
        return (UserDefaults(suiteName: suite)!, suite)
    }

    // MARK: 本地书身份

    @Test func originalStemDropsCopySuffixAndNormalizes() {
        #expect(LocalBookIdentity.originalStem("回归 (2)") == "回归")
        #expect(LocalBookIdentity.originalStem("回归 (12)") == "回归")
        #expect(LocalBookIdentity.originalStem("  Book Title  ") == "book title")
        // 不是数字的括号是书名的一部分。
        #expect(LocalBookIdentity.originalStem("三体 (上)") == "三体 (上)")
        #expect(LocalBookIdentity.originalStem("第 (2) 卷 续") == "第 (2) 卷 续")
        #expect(LocalBookIdentity.originalStem("(2)") == "(2)")
        // Unicode 组合形式不同也算同一个名字。
        #expect(LocalBookIdentity.sameOriginalFile("Cafe\u{301}", "Café (3)"))
        #expect(!LocalBookIdentity.sameOriginalFile("回归", "回归 续"))
    }

    @Test func localFormatsAreGroupedByReader() {
        func format(_ name: String) -> String? { LocalBookIdentity.format(ofFileURL: URL(fileURLWithPath: "/tmp/LocalBooks/" + name)) }
        #expect(format("a.cbz") == "comic")
        #expect(format("a.ZIP") == "comic")
        #expect(format("a.pdf") == "pdf")
        #expect(format("a.m4b") == "audio")
        #expect(format("a.mp3") == "audio")
        #expect(format("a.audiobook") == "audio")
        #expect(format("a.epub") == "epub")
        #expect(format("a.txt") == "txt")
        #expect(format("noext") == "file")
        #expect(LocalBookIdentity.format(ofBookURL: "https://source.test/book/1") == nil)

        let local = Book(bookUrl: "file:///tmp/LocalBooks/a.pdf", name: "书", author: "作者")
        #expect(local.localFormat == "pdf")
        let online = Book(bookUrl: "https://source.test/1", name: "书", author: "作者", origin: "https://source.test")
        #expect(online.localFormat == nil)
    }

    @Test func bookmarksBelongToTheirFormat() {
        let pdf = Book(bookUrl: "file:///tmp/LocalBooks/书.pdf", name: "书", author: "作者")
        let audio = Book(bookUrl: "file:///tmp/LocalBooks/书.m4b", name: "书", author: "作者")
        let online = Book(bookUrl: "https://source.test/1", name: "书", author: "作者", origin: "https://source.test")
        var bookmark = Bookmark()
        bookmark.bookName = "书"
        bookmark.bookAuthor = "作者"
        // 旧书签没有格式：照旧按书名作者。
        #expect(bookmark.belongs(to: pdf) && bookmark.belongs(to: audio) && bookmark.belongs(to: online))
        bookmark.bookFormat = "pdf"
        #expect(bookmark.belongs(to: pdf))
        #expect(!bookmark.belongs(to: audio))
        #expect(bookmark.belongs(to: online))
        bookmark.bookAuthor = "别人"
        #expect(!bookmark.belongs(to: pdf))
    }

    @Test func bookmarkFormatSurvivesCoding() throws {
        var bookmark = Bookmark()
        bookmark.bookName = "书"
        bookmark.bookFormat = "audio"
        let decoded = try JSONDecoder().decode(Bookmark.self, from: JSONEncoder().encode(bookmark))
        #expect(decoded.bookFormat == "audio")
        let legacy = try JSONDecoder().decode(Bookmark.self, from: Data(#"{"bookName":"书","bookAuthor":"作者"}"#.utf8))
        #expect(legacy.bookFormat == nil)
    }

    @Test func legacyComicEPUBIsRecognized() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func makeZip(_ url: URL, _ files: [(String, Data)]) throws {
            let archive = try Archive(url: url, accessMode: .create)
            for (path, data) in files {
                try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                    data.subdata(in: Int(position)..<Int(position) + size)
                }
            }
        }
        let comic = directory.appendingPathComponent("漫画.epub")
        try makeZip(comic, [("mimetype", Data("application/epub+zip".utf8)), ("OPS/style/comic.css", Data("img{}".utf8))])
        let book = directory.appendingPathComponent("小说.epub")
        try makeZip(book, [("mimetype", Data("application/epub+zip".utf8)), ("OPS/text.xhtml", Data("<p/>".utf8))])
        #expect(LocalMangaArchive.isLegacyComicEPUB(comic))
        #expect(!LocalMangaArchive.isLegacyComicEPUB(book))
        #expect(!LocalMangaArchive.isLegacyComicEPUB(directory.appendingPathComponent("不存在.epub")))
    }

    // MARK: PDF 位图上限

    @Test func rasterScaleIsCappedForTallPages() {
        // A4 页 2000 像素宽：不受影响。
        let a4 = LocalFixedPageBook.cappedRasterScale(pointWidth: 595, pointHeight: 842, scale: 2000.0 / 595)
        #expect(abs(a4 - 2000.0 / 595) < 0.0001)
        // 细长页：总像素和高度都不超过上限。
        let tallScale = LocalFixedPageBook.cappedRasterScale(pointWidth: 600, pointHeight: 30_000, scale: 3)
        #expect(tallScale < 3)
        #expect(600 * tallScale * 30_000 * tallScale <= LocalFixedPageBook.maxRasterPixelCount + 1)
        #expect(30_000 * tallScale <= LocalFixedPageBook.maxRasterPixelHeight + 0.001)
        // 很窄很高：高度上限先起作用。
        let needle = LocalFixedPageBook.cappedRasterScale(pointWidth: 10, pointHeight: 100_000, scale: 2)
        #expect(abs(100_000 * needle - LocalFixedPageBook.maxRasterPixelHeight) < 0.01)
        // 尺寸无效时原样返回。
        #expect(LocalFixedPageBook.cappedRasterScale(pointWidth: 0, pointHeight: 100, scale: 2) == 2)
        #expect(LocalFixedPageBook.cappedRasterScale(pointWidth: 100, pointHeight: 100, scale: 0) == 0)
    }

    @Test func maxRasterPointWidthFollowsAspectRatio() {
        // 普通页：只受 2000 像素宽限制。
        #expect(abs(LocalFixedPageBook.maxRasterPointWidth(aspectRatio: 1.414, scale: 2, maxPixelWidth: 2000) - 1000) < 0.001)
        // 细长页（高是宽的 20 倍）：按总像素算出的宽度更小。
        let tall = LocalFixedPageBook.maxRasterPointWidth(aspectRatio: 20, scale: 2, maxPixelWidth: 2000)
        let pixelWidth = tall * 2
        #expect(pixelWidth < 2000)
        #expect(pixelWidth * pixelWidth * 20 <= LocalFixedPageBook.maxRasterPixelCount + 1)
        #expect(pixelWidth * 20 <= LocalFixedPageBook.maxRasterPixelHeight + 0.001)
        // 比例未知：只按宽度。
        #expect(LocalFixedPageBook.maxRasterPointWidth(aspectRatio: 0, scale: 2, maxPixelWidth: 2000) == 1000)
        #expect(LocalFixedPageBook.maxRasterPointWidth(aspectRatio: 1, scale: 0, maxPixelWidth: 2000) == 0)
    }

    // MARK: 固定页点击区域

    @Test func tapZoneDefaultsMatchTheClassicGrid() {
        let ltr = FixedPageTapZones.defaultActions(isRTL: false)
        let p = FixedPageTapZones.previousPage, n = FixedPageTapZones.nextPage, m = FixedPageTapZones.menu
        #expect(ltr == [p, p, n, p, m, n, p, n, n])
        #expect(FixedPageTapZones.defaultActions(isRTL: true) == [n, p, p, n, m, p, n, n, p])
    }

    @Test func tapZoneIndexAndStoredActions() {
        #expect(FixedPageTapZones.zoneIndex(x: 0, y: 0, width: 300, height: 600) == 0)
        #expect(FixedPageTapZones.zoneIndex(x: 150, y: 300, width: 300, height: 600) == 4)
        #expect(FixedPageTapZones.zoneIndex(x: 299, y: 599, width: 300, height: 600) == 8)
        #expect(FixedPageTapZones.zoneIndex(x: 300, y: 600, width: 300, height: 600) == 8)
        #expect(FixedPageTapZones.zoneIndex(x: -5, y: 250, width: 300, height: 600) == 3)
        #expect(FixedPageTapZones.zoneIndex(x: 10, y: 10, width: 0, height: 600) == nil)

        // 没存过：默认布局。
        #expect(FixedPageTapZones.actions(from: nil, isRTL: false) == FixedPageTapZones.defaultActions(isRTL: false))
        // 存了一部分、有认不出的值、中间想改成别的：缺的用默认，中间总是菜单。
        let stored = "\(FixedPageTapZones.tableOfContents),99, \(FixedPageTapZones.bookmark),x,\(FixedPageTapZones.nextChapter)"
        let actions = FixedPageTapZones.actions(from: stored, isRTL: false)
        #expect(actions.count == 9)
        #expect(actions[0] == FixedPageTapZones.tableOfContents)
        #expect(actions[1] == FixedPageTapZones.previousPage)
        #expect(actions[2] == FixedPageTapZones.bookmark)
        #expect(actions[3] == FixedPageTapZones.previousPage)
        #expect(actions[4] == FixedPageTapZones.menu)
        let all = [FixedPageTapZones.none, 1, 2, 3, 4, 7, 10, 0, 1]
        let roundTrip = FixedPageTapZones.actions(from: FixedPageTapZones.encode(all), isRTL: true)
        var expected = all
        expected[4] = FixedPageTapZones.menu
        #expect(roundTrip == expected)
    }

    // MARK: 有声书

    @Test func chapterAfterFinishingFollowsPlayMode() {
        #expect(LocalAudiobook.chapterAfterFinishing(0, count: 3, mode: .listEndStop) == 1)
        #expect(LocalAudiobook.chapterAfterFinishing(2, count: 3, mode: .listEndStop) == nil)
        #expect(LocalAudiobook.chapterAfterFinishing(1, count: 3, mode: .singleLoop) == 1)
        #expect(LocalAudiobook.chapterAfterFinishing(2, count: 3, mode: .listLoop) == 0)
        #expect(LocalAudiobook.chapterAfterFinishing(0, count: 3, mode: .listLoop) == 1)
        #expect(LocalAudiobook.chapterAfterFinishing(0, count: 0, mode: .listLoop) == nil)
        // 随机：不重复刚放完的那一章。
        #expect(LocalAudiobook.chapterAfterFinishing(1, count: 3, mode: .random, random: { _ in 0 }) == 0)
        #expect(LocalAudiobook.chapterAfterFinishing(1, count: 3, mode: .random, random: { _ in 1 }) == 2)
        #expect(LocalAudiobook.chapterAfterFinishing(0, count: 1, mode: .random) == 0)
        for _ in 0..<50 {
            let pick = LocalAudiobook.chapterAfterFinishing(2, count: 5, mode: .random)
            #expect(pick != nil && pick != 2 && (0..<5).contains(pick!))
        }
        // 越界的序号按最后一章算。
        #expect(LocalAudiobook.chapterAfterFinishing(9, count: 3, mode: .listEndStop) == nil)
        #expect(LocalAudiobookPlayMode(rawValue: 3) == .listLoop)
    }

    @Test func openingSkipAndClosingCredits() {
        #expect(LocalAudiobook.openingSkip(opening: 30, closing: 20, duration: 600) == 30)
        #expect(LocalAudiobook.openingSkip(opening: 0, closing: 20, duration: 600) == 0)
        // 章太短：不跳。
        #expect(LocalAudiobook.openingSkip(opening: 30, closing: 30, duration: 50) == 0)
        // 时长未知：照跳。
        #expect(LocalAudiobook.openingSkip(opening: 30, closing: 30, duration: 0) == 30)
        // 超过上限按上限。
        #expect(LocalAudiobook.openingSkip(opening: 5_000, closing: 0, duration: 0) == Double(LocalAudiobook.maxCreditsSeconds))

        #expect(LocalAudiobook.reachedClosingCredits(elapsed: 581, duration: 600, opening: 30, closing: 20))
        #expect(!LocalAudiobook.reachedClosingCredits(elapsed: 579, duration: 600, opening: 30, closing: 20))
        #expect(!LocalAudiobook.reachedClosingCredits(elapsed: 599, duration: 600, opening: 30, closing: 0))
        #expect(!LocalAudiobook.reachedClosingCredits(elapsed: 45, duration: 50, opening: 30, closing: 30))
        #expect(!LocalAudiobook.reachedClosingCredits(elapsed: 45, duration: 0, opening: 0, closing: 30))
    }

    @Test func creditsAreStoredPerBookAndFollowRenames() {
        let (defaults, suite) = scratchDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cache) }
        let url = "file:///tmp/LocalBooks/%E4%B9%A6.m4b"
        #expect(isZero(LocalAudiobook.credits(forBookURL: url, defaults: defaults)))
        LocalAudiobook.setCredits(opening: 15, closing: 9_999, forBookURL: url, defaults: defaults)
        let saved = LocalAudiobook.credits(forBookURL: url, defaults: defaults)
        #expect(saved.opening == 15)
        #expect(saved.closing == LocalAudiobook.maxCreditsSeconds)
        // 按文件名存：沙盒路径变了照样读得到。
        #expect(LocalAudiobook.credits(forBookURL: "file:///var/other/LocalBooks/%E4%B9%A6.m4b", defaults: defaults).opening == 15)

        // 改名：跟着新名字走，旧名字清掉。
        let renamed = "file:///tmp/LocalBooks/%E6%96%B0.m4b"
        LocalBookArtifacts.move(from: url, to: renamed, defaults: defaults, cacheRoot: cache)
        #expect(LocalAudiobook.credits(forBookURL: renamed, defaults: defaults).opening == 15)
        #expect(isZero(LocalAudiobook.credits(forBookURL: url, defaults: defaults)))

        // 删书：清掉。
        LocalBookArtifacts.remove(forBookURL: renamed, defaults: defaults, cacheRoot: cache)
        #expect(defaults.string(forKey: LocalAudiobook.creditsKey(forBookURL: renamed)) == nil)

        // 设成 0 / 0：不留键。
        LocalAudiobook.setCredits(opening: 10, closing: 0, forBookURL: url, defaults: defaults)
        LocalAudiobook.setCredits(opening: 0, closing: 0, forBookURL: url, defaults: defaults)
        #expect(defaults.object(forKey: LocalAudiobook.creditsKey(forBookURL: url)) == nil)
        // 存坏了的值按 0 读。
        defaults.set("abc", forKey: LocalAudiobook.creditsKey(forBookURL: url))
        #expect(isZero(LocalAudiobook.credits(forBookURL: url, defaults: defaults)))
    }

    @Test func bookmarkTargetAndText() {
        #expect(target(chapterIndex: 2, positionMs: 61_000, chapterCount: 5) == [2, 61_000])
        #expect(target(chapterIndex: 9, positionMs: 61_000, chapterCount: 5) == [4, 0])
        #expect(target(chapterIndex: -1, positionMs: 61_000, chapterCount: 5) == [0, 0])
        #expect(target(chapterIndex: 1, positionMs: -5, chapterCount: 5) == [1, 0])
        #expect(target(chapterIndex: 1, positionMs: 100, chapterCount: 0) == [0, 0])
        #expect(LocalAudiobook.bookmarkText(chapterTitle: " 第一章 ", positionMs: 754_000) == "第一章 · " + LocalAudiobook.formatTime(754))
        #expect(LocalAudiobook.bookmarkText(chapterTitle: "", positionMs: 5_000) == LocalAudiobook.formatTime(5))
    }

    // MARK: TXT 全书搜索

    @Test func appendHitsFindsEveryOccurrenceWithSnippets() {
        var hits: [LocalTextSearchHit] = []
        let content = "开头。Swift 很好用，swift 也很快。\n第二行 SWIFT。"
        LocalTextBookSearch.appendHits(of: "swift", in: content, chapterIndex: 3, chapterTitle: "第四章", into: &hits, limit: 10)
        #expect(hits.count == 3)
        #expect(hits.map(\.occurrence) == [0, 1, 2])
        #expect(hits.map(\.id) == [0, 1, 2])
        #expect(hits.allSatisfy { $0.chapterIndex == 3 && $0.chapterTitle == "第四章" })
        for hit in hits {
            let snippet = hit.snippet as NSString
            #expect(NSMaxRange(hit.match) <= snippet.length)
            #expect(snippet.substring(with: hit.match).lowercased() == "swift")
            #expect(!hit.snippet.contains("\n"))
        }
        // 上限。
        var limited: [LocalTextSearchHit] = []
        LocalTextBookSearch.appendHits(of: "swift", in: content, chapterIndex: 0, chapterTitle: "", into: &limited, limit: 2)
        #expect(limited.count == 2)
        // 空关键字、空正文。
        var none: [LocalTextSearchHit] = []
        LocalTextBookSearch.appendHits(of: "", in: content, chapterIndex: 0, chapterTitle: "", into: &none, limit: 5)
        LocalTextBookSearch.appendHits(of: "a", in: "", chapterIndex: 0, chapterTitle: "", into: &none, limit: 5)
        #expect(none.isEmpty)
    }

    @Test func snippetDoesNotSplitComposedCharacters() {
        let emoji = String(repeating: "👨‍👩‍👧", count: 30)
        let content = emoji + "关键字" + emoji
        var hits: [LocalTextSearchHit] = []
        LocalTextBookSearch.appendHits(of: "关键字", in: content, chapterIndex: 0, chapterTitle: "", into: &hits, limit: 5)
        guard let hit = hits.first else {
            Issue.record("没有找到关键字")
            return
        }
        #expect((hit.snippet as NSString).substring(with: hit.match) == "关键字")
        #expect(!hit.snippet.unicodeScalars.contains("\u{FFFD}"))
        // 开头、结尾都是完整的字。
        #expect(hit.snippet.hasPrefix("👨‍👩‍👧"))
        #expect(hit.snippet.hasSuffix("👨‍👩‍👧"))
    }

    @Test func locationOfOccurrence() {
        let content = "abcABCabc"
        #expect(LocalTextBookSearch.location(of: "abc", occurrence: 0, in: content) == 0)
        #expect(LocalTextBookSearch.location(of: "abc", occurrence: 1, in: content) == 3)
        #expect(LocalTextBookSearch.location(of: "abc", occurrence: 2, in: content) == 6)
        #expect(LocalTextBookSearch.location(of: "abc", occurrence: 3, in: content) == nil)
        #expect(LocalTextBookSearch.location(of: "", occurrence: 0, in: content) == nil)
        #expect(LocalTextBookSearch.location(of: "abc", occurrence: -1, in: content) == nil)
    }

    @Test func searchTextScansTheWholeTXT() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("全书搜索.txt")
        let text = "第一章 开始\n他拿起了宝剑。\n第二章 继续\n没有那个词。\n第三章 结束\n宝剑又出现了，宝剑！\n"
        try Data(text.utf8).write(to: source)
        let service = LocalBookService()
        let stored = try service.importFile(at: source, into: directory.appendingPathComponent("Library", isDirectory: true))
        let chapters = try service.loadChapters(book: stored.book).chapters
        #expect(chapters.count >= 3)

        let hits = try service.searchText(book: stored.book, chapters: chapters, query: " 宝剑 ")
        #expect(hits.count == 3)
        #expect(hits.map(\.id) == [0, 1, 2])
        let titles = hits.map(\.chapterTitle)
        #expect(titles.first?.contains("第一章") == true)
        #expect(titles.last?.contains("第三章") == true)
        #expect(hits.filter { $0.chapterTitle.contains("第三章") }.map(\.occurrence) == [0, 1])
        // 上限、取消、空关键字。
        #expect(try service.searchText(book: stored.book, chapters: chapters, query: "宝剑", limit: 1).count == 1)
        #expect(try service.searchText(book: stored.book, chapters: chapters, query: "宝剑", isCancelled: { true }).isEmpty)
        #expect(try service.searchText(book: stored.book, chapters: chapters, query: "   ").isEmpty)
        #expect(try service.searchText(book: stored.book, chapters: chapters, query: "不存在的词").isEmpty)
    }
}

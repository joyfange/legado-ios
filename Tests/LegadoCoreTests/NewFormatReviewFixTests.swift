import Foundation
import Testing
import ZIPFoundation
@testable import LegadoCore

/// 新增文件类型（有声书、JSON 电子书、固定页书）复查修复的回归测试。
struct NewFormatReviewFixTests {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeZip(at url: URL, files: [(String, Data)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in files {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
    }

    // MARK: JSON 电子书不能抢走书源导入

    @Test func subscriptionListsAndBookmarksAreNotJSONBooks() throws {
        let samples = [
            // 书源 / 订阅源的订阅清单：书源导入会挨个下载这些链接。
            #"{"sourceUrls": ["https://a.test/source.json", "https://b.test/more.json"]}"#,
            // 只有链接的数组。
            #"["https://a.test/source.json", "https://b.test/more.json"]"#,
            #"{"data": ["https://a.test/1.json"]}"#,
            // 导出的书签（有章节名和摘录，但不是书）。
            #"[{"bookName": "书", "bookAuthor": "作者", "chapterName": "第一章", "bookText": "摘录", "content": "笔记"}]"#
        ]
        for sample in samples {
            #expect(JSONBookEPUBConverter.document(from: Data(sample.utf8), fallbackTitle: "x") == nil, "\(sample)")
        }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = directory.appendingPathComponent("订阅.json")
        try Data(samples[0].utf8).write(to: manifest)
        #expect(!LocalBookConversion.isJSONBook(manifest))
        #expect(!LocalBookService.canImport(manifest))
    }

    @Test func chapterTextThatMentionsLinksIsStillABook() throws {
        let json = #"[{"title": "第一章", "content": "访问 https://a.test 看更多"}, "https://b.test 第二段正文"]"#
        let document = try #require(JSONBookEPUBConverter.document(from: Data(json.utf8), fallbackTitle: "书"))
        #expect(document.chapters.count == 2)
        #expect(!JSONBookEPUBConverter.isLinkList([JSONBookEPUBConverter.Chapter(title: "序", body: "https://a.test")]))
        #expect(JSONBookEPUBConverter.isLinkList([JSONBookEPUBConverter.Chapter(title: "", body: "HTTPS://A.test/x.json")]))
    }

    // MARK: 有声书解压缓存

    @Test func concurrentExtractionOfTheSameTrackKeepsACompleteFile() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let archiveURL = directory.appendingPathComponent("书.audiobook")
        var track = Data(count: 600_000)
        for index in track.indices { track[index] = UInt8(truncatingIfNeeded: index &* 31) }
        try makeZip(at: archiveURL, files: [("1.mp3", track)])
        let cache = directory.appendingPathComponent("cache", isDirectory: true)
        let target = LocalAudiobook.cachedTrackURL(index: 0, entryPath: "1.mp3", in: cache)
        #expect(target.lastPathComponent == "0000.mp3")

        // 预先解压和换章同时解同一章：都成功，最后的文件完整，不留临时文件。
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { try LocalAudiobook.extractEntry("1.mp3", from: archiveURL, to: target) }
            }
            try await group.waitForAll()
        }
        #expect(try Data(contentsOf: target) == track)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        #expect(leftovers == ["0000.mp3"])

        // 已经解好时直接用，不覆盖。
        try LocalAudiobook.extractEntry("1.mp3", from: archiveURL, to: target)
        #expect(try Data(contentsOf: target) == track)
    }

    @Test func pruningKeepsWantedTracksAndTheirPartialFiles() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["0001.mp3", "0002.mp3", "0003.mp3", "0002.mp3.ABC.part", "0005.mp3.DEF.part"] {
            try Data("x".utf8).write(to: directory.appendingPathComponent(name))
        }
        LocalAudiobook.pruneCache(in: directory, keeping: ["0002.mp3", "0003.mp3"])
        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        #expect(remaining == ["0002.mp3", "0002.mp3.ABC.part", "0003.mp3"])
    }

    @Test func cachedTrackNamesIgnoreOddEntryNames() {
        let directory = URL(fileURLWithPath: "/tmp/cache", isDirectory: true)
        #expect(LocalAudiobook.cachedTrackURL(index: 12, entryPath: "第 1 集/开场#?.M4A", in: directory).lastPathComponent == "0012.m4a")
        #expect(LocalAudiobook.cachedTrackURL(index: 3, entryPath: "奇怪/没有扩展名", in: directory).lastPathComponent == "0003.audio")
        let folder = LocalAudiobook.playbackCacheDirectory(forBookURL: "file:///books/%E5%B9%BF%E6%92%AD%E5%89%A7%20%231.audiobook",
                                                           root: directory)
        #expect(folder.lastPathComponent == "广播剧 #1.audiobook")
        #expect(LocalAudiobook.playbackCacheDirectory(forBookURL: "", root: directory).lastPathComponent == "book")
    }

    // MARK: 删书 / 改名时的附属数据

    @Test func artifactsAreRemovedAndMovedWithTheLibraryFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "NewFormatReviewFixTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cacheRoot = directory.appendingPathComponent("caches", isDirectory: true)

        let old = directory.appendingPathComponent("漫画 (2).cbz").absoluteString
        let renamed = directory.appendingPathComponent("新名字.cbz").absoluteString
        let oldKey = LocalBookArtifacts.fixedPageConfigurationKey(forBookURL: old)
        #expect(oldKey == "fixedPage.configuration.漫画 (2).cbz")
        defaults.set(Data("config".utf8), forKey: oldKey)
        let oldCache = LocalAudiobook.playbackCacheDirectory(forBookURL: old, root: cacheRoot)
        try FileManager.default.createDirectory(at: oldCache, withIntermediateDirectories: true)

        LocalBookArtifacts.move(from: old, to: renamed, defaults: defaults, cacheRoot: cacheRoot)
        #expect(defaults.data(forKey: oldKey) == nil)
        #expect(defaults.data(forKey: LocalBookArtifacts.fixedPageConfigurationKey(forBookURL: renamed)) == Data("config".utf8))
        #expect(!FileManager.default.fileExists(atPath: oldCache.path))

        let renamedCache = LocalAudiobook.playbackCacheDirectory(forBookURL: renamed, root: cacheRoot)
        try FileManager.default.createDirectory(at: renamedCache, withIntermediateDirectories: true)
        LocalBookArtifacts.remove(forBookURL: renamed, defaults: defaults, cacheRoot: cacheRoot)
        #expect(defaults.data(forKey: LocalBookArtifacts.fixedPageConfigurationKey(forBookURL: renamed)) == nil)
        #expect(!FileManager.default.fileExists(atPath: renamedCache.path))
    }

    // MARK: 没有扩展名的音频

    @Test func bareMP3AndADTSFramesAreRecognized() {
        func header(_ bytes: [UInt8]) -> Data { Data(bytes + [UInt8](repeating: 0, count: 16 - bytes.count)) }
        // MPEG-1 Layer III，128 kbps，44.1 kHz。
        #expect(LocalAudiobookSniffer.audioExtension(header: header([0xFF, 0xFB, 0x90, 0x64])) == "mp3")
        // MPEG-2 Layer III。
        #expect(LocalAudiobookSniffer.audioExtension(header: header([0xFF, 0xF3, 0x48, 0xC4])) == "mp3")
        // ADTS AAC（无 CRC / 有 CRC）。
        #expect(LocalAudiobookSniffer.audioExtension(header: header([0xFF, 0xF1, 0x50, 0x80])) == "aac")
        #expect(LocalAudiobookSniffer.audioExtension(header: header([0xFF, 0xF9, 0x50, 0x80])) == "aac")
        // UTF-16 小端 BOM 开头的文字、JPEG、保留的码率 / 采样率都不是音频。
        #expect(LocalAudiobookSniffer.audioExtension(header: header([0xFF, 0xFE, 0x2C, 0x67])) == nil)
        #expect(LocalAudiobookSniffer.audioExtension(header: header([0xFF, 0xD8, 0xFF, 0xE0])) == nil)
        #expect(LocalAudiobookSniffer.audioExtension(header: header([0xFF, 0xFB, 0xF0, 0x64])) == nil)
        #expect(LocalAudiobookSniffer.audioExtension(header: header([0xFF, 0xFB, 0x9C, 0x64])) == nil)
        #expect(LocalAudiobookSniffer.audioExtension(header: header([0xFF, 0xF1, 0x7C, 0x80])) == nil)
    }
}

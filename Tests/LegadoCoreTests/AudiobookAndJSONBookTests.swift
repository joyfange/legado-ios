import Foundation
import Testing
import ZIPFoundation
@testable import LegadoCore

/// 移植自 Yuedu-reader 的本地导入格式：有声书（音频文件、装着音频的 ZIP）和 JSON 电子书。
struct AudiobookAndJSONBookTests {
    /// 1×1 的 PNG（压缩包里的封面）。
    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAAABJRU5ErkJggg==")!

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// `seconds` 秒的静音 WAV（8 kHz、16 位、单声道）。
    static func wav(seconds: Double = 1) -> Data {
        let sampleRate: UInt32 = 8_000
        let samples = Int(Double(sampleRate) * seconds)
        let dataSize = UInt32(samples * 2)
        var data = Data()
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(36 + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append32(16)
        append16(1)
        append16(1)
        append32(sampleRate)
        append32(sampleRate * 2)
        append16(2)
        append16(16)
        data.append(contentsOf: Array("data".utf8))
        append32(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }

    private func makeZip(at url: URL, files: [(String, Data)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in files {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
    }

    // MARK: 有声书

    @Test func singleAudioFileIsStoredAsIsAsAudiobook() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("三体_第一部.wav")
        try Self.wav().write(to: source)
        #expect(LocalBookService.canImport(source))
        #expect(LocalBookService.importableExtensions.isSuperset(of: ["mp3", "m4a", "m4b", "aac", "flac", "wav"]))

        let stored = try LocalBookService().importFile(at: source, into: directory.appendingPathComponent("Library", isDirectory: true))
        let url = try #require(URL(string: stored.book.bookUrl))
        #expect(url.pathExtension == "wav")
        #expect(LocalAudiobook.isAudiobook(stored.book))
        #expect(!LocalFixedPageBook.isFixedPage(stored.book))
        #expect(stored.book.type == 32)
        #expect(stored.book.name == "三体 第一部")
        #expect(stored.chapters.map(\.title) == ["三体 第一部"])
        let info = try LocalAudiobook.inspect(url: url)
        #expect(info.isArchive == false)
        #expect(abs((info.totalDuration ?? 0) - 1) < 0.1)
        #expect(try LocalBookService().loadChapters(book: stored.book).chapters.count == 1)
        #expect(throws: LocalBookError.self) {
            try LocalBookService().loadContent(book: stored.book, chapter: stored.chapters[0])
        }
    }

    @Test func brokenAudioFileIsRefused() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("坏文件.mp3")
        try Data("not audio".utf8).write(to: source)
        #expect(throws: LocalAudiobookError.cannotReadAudio) {
            try LocalBookService().importFile(at: source, into: directory.appendingPathComponent("Library", isDirectory: true))
        }
    }

    @Test func audioZipIsStoredAsAudiobookArchiveWithTracksInNaturalOrder() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("广播剧.zip")
        let first = Self.wav(seconds: 0.5)
        let second = Self.wav(seconds: 1)
        try makeZip(at: source, files: [
            ("广播剧/10_尾声.wav", second),
            ("广播剧/2_开场.wav", first),
            ("__MACOSX/广播剧/._2_开场.wav", Data("x".utf8)),
            ("广播剧/cover.png", Self.png),
            ("广播剧/001.jpg", Self.png)
        ])
        // 夹着图片也按有声书算（先看音频）。
        #expect(LocalAudiobook.containsAudio(source))
        #expect(LocalAudiobook.storedExtension(forImporting: source) == "audiobook")
        #expect(try LocalAudiobook.audioEntryPaths(in: source) == ["广播剧/2_开场.wav", "广播剧/10_尾声.wav"])

        let service = LocalFileService(directory: directory.appendingPathComponent("Library", isDirectory: true))
        let stored = try await service.importFile(from: source)
        #expect(stored.lastPathComponent == "广播剧.audiobook")
        #expect(try await service.list().map(\.url.lastPathComponent) == ["广播剧.audiobook"])

        let report = try LocalBookService().openFile(at: stored)
        #expect(report.book.type == 32)
        #expect(report.chapters.map(\.title) == ["2 开场", "10 尾声"])
        #expect(report.book.coverUrl?.hasPrefix("data:image/png;base64,") == true)

        let extracted = directory.appendingPathComponent("cache/0001.wav")
        try LocalAudiobook.extractEntry("广播剧/10_尾声.wav", from: stored, to: extracted)
        #expect(try Data(contentsOf: extracted) == second)

        // 导出时还原成 .zip。
        let exporter = BookFileExporter(directory: directory.appendingPathComponent("Exports", isDirectory: true))
        let export = try await exporter.originalFile(stored, filename: "广播剧")
        #expect(export.url.pathExtension == "zip")
        #expect(LocalAudiobook.containsAudio(export.url))
    }

    @Test func comicZipAndRenamedEPUBAreNotAudiobooks() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let comic = directory.appendingPathComponent("漫画.zip")
        try makeZip(at: comic, files: [("1.png", Self.png)])
        #expect(LocalAudiobook.storedExtension(forImporting: comic) == nil)
        let report = try LocalBookService().importFile(at: comic, into: directory.appendingPathComponent("Library", isDirectory: true))
        #expect(URL(string: report.book.bookUrl)?.pathExtension == "zip")
        #expect(LocalFixedPageBook.isFixedPage(report.book))
        #expect(!LocalAudiobook.isAudiobook(report.book))
    }

    @Test func audioHeadersAreRecognized() {
        #expect(LocalAudiobookSniffer.audioExtension(header: Self.wav()) == "wav")
        #expect(LocalAudiobookSniffer.audioExtension(header: Data([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, 0, 0, 0])) == "mp3")
        #expect(LocalAudiobookSniffer.audioExtension(header: Data("fLaC\0\0\0\0\0\0\0\0".utf8)) == "flac")
        #expect(LocalAudiobookSniffer.audioExtension(header: Data([0, 0, 0, 0x20] + Array("ftypM4B ".utf8) + [0, 0])) == "m4b")
        #expect(LocalAudiobookSniffer.audioExtension(header: Data([0, 0, 0, 0x20] + Array("ftypisom".utf8) + [0, 0])) == nil)
        #expect(LocalAudiobookSniffer.audioExtension(header: Data("%PDF-1.7\n\n\n\n".utf8)) == nil)
    }

    @Test func chapterMarkersAndTimeFormatting() {
        let chapters = [
            LocalAudiobookChapter(title: "序", start: 0, duration: 60),
            LocalAudiobookChapter(title: "第一章", start: 60, duration: 600),
            LocalAudiobookChapter(title: "第二章", start: 660, duration: 900)
        ]
        #expect(LocalAudiobook.chapterIndex(forTime: 0, chapters: chapters) == 0)
        #expect(LocalAudiobook.chapterIndex(forTime: 59.9, chapters: chapters) == 0)
        #expect(LocalAudiobook.chapterIndex(forTime: 60, chapters: chapters) == 1)
        #expect(LocalAudiobook.chapterIndex(forTime: 5_000, chapters: chapters) == 2)
        #expect(LocalAudiobook.formatTime(65) == "01:05")
        #expect(LocalAudiobook.formatTime(3_723) == "1:02:03")
        #expect(LocalAudiobook.formatTime(.nan) == "--:--")
    }

    // MARK: JSON 电子书

    @Test func jsonBookIsConvertedToEPUB() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("下载的小说.json")
        let json = #"""
            {"book": {"title": "山海经异闻", "author": "佚名"},
             "chapters": [
               {"title": "第一章 青丘", "content": "青丘之山，其阳多玉。\n有兽焉，其状如狐而九尾。"},
               {"chapterName": "第二章 招摇", "paragraphs": ["招摇之山，临于西海之上。", "多桂，多金玉。"]}
             ]}
            """#
        try Data(json.utf8).write(to: source)
        #expect(JSONBookEPUBConverter.isBook(source))
        #expect(LocalBookConversion.isJSONBook(source))
        #expect(LocalBookService.canImport(source))
        // 不把 .json 整个算进可导入的扩展名（书源、规则 JSON 照旧走原来的导入）。
        #expect(!LocalBookService.importableExtensions.contains("json"))

        let report = try LocalBookService().importFile(at: source, into: directory.appendingPathComponent("Library", isDirectory: true))
        #expect(URL(string: report.book.bookUrl)?.pathExtension == "epub")
        #expect(report.book.name == "山海经异闻")
        #expect(report.book.author == "佚名")
        #expect(report.chapters.map(\.title) == ["第一章 青丘", "第二章 招摇"])
        let content = try LocalBookService().loadContent(book: report.book, chapter: report.chapters[1]).content
        #expect(content.contains("多桂，多金玉。"))

        let service = LocalFileService(directory: directory.appendingPathComponent("Files", isDirectory: true))
        let stored = try await service.importFile(from: source)
        #expect(stored.lastPathComponent == "下载的小说.epub")
    }

    @Test func jsonChapterArrayAndSingleContentAreBooks() throws {
        let chapters = Data(#"[{"title": "一", "text": "正文一"}, {"title": "二", "text": "正文二"}]"#.utf8)
        let document = try #require(JSONBookEPUBConverter.document(from: chapters, fallbackTitle: "文件名"))
        #expect(document.title == "文件名")
        #expect(document.chapters.map(\.title) == ["一", "二"])
        let single = Data(#"{"name": "短篇", "content": "只有一段正文"}"#.utf8)
        let short = try #require(JSONBookEPUBConverter.document(from: single, fallbackTitle: "x"))
        #expect(short.title == "短篇")
        #expect(short.chapters == [JSONBookEPUBConverter.Chapter(title: "", body: "只有一段正文")])
    }

    @Test func configurationJSONIsNotABook() {
        let samples = [
            ##"[{"bookSourceUrl": "https://a.test", "bookSourceName": "书源", "ruleContent": {"content": "#content"}}]"##,
            #"{"bookSourceUrl": "https://a.test", "bookSourceName": "书源"}"#,
            #"[{"sourceUrl": "https://rss.test", "sourceName": "订阅", "ruleArticles": "a"}]"#,
            #"[{"name": "净化", "pattern": "广告", "replacement": "", "isRegex": false}]"#,
            #"[{"id": 1, "name": "朗读", "url": "https://tts.test", "contentType": "audio/mpeg"}]"#,
            #"[{"name": "目录", "rule": "^第.+章", "example": "第一章"}]"#,
            #"{"title": "只有书名"}"#,
            #"[{"title": "只有章名"}, {"title": "还是章名"}]"#,
            "not json"
        ]
        for sample in samples {
            #expect(JSONBookEPUBConverter.document(from: Data(sample.utf8), fallbackTitle: "x") == nil, "\(sample)")
        }
    }
}

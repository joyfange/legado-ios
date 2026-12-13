// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Core/Audio/LocalAudiobookArchive.swift (which files count as audio, natural order of a zip's tracks,
// chapter titles from file names, m4b / mp4 chapter markers, title / artist / artwork metadata, the cover image
// inside a zip); adapted for 墨卷 (Legado iOS): ZIPFoundation 0.9.20 synchronous API, GB18030 entry names
// (shared with the comic archive), the zip stays as one file in the library and a track is extracted only when
// it is played, simplified Chinese text. See THIRD_PARTY_NOTICES.md.

import AVFoundation
import Foundation
import ImageIO
import ZIPFoundation

/// 有声书的一章：压缩包里的一个音频文件，或单个音频文件（m4b 等）里按章节标记划出的一段。
public struct LocalAudiobookChapter: Equatable, Sendable {
    public var title: String
    /// 压缩包里的条目路径；单个音频文件时为 nil。
    public var entryPath: String?
    /// 单个文件里这一章从第几秒开始、有多长（文件没有章节标记时为 nil，整本是一章）。
    public var start: Double?
    public var duration: Double?

    public init(title: String, entryPath: String? = nil, start: Double? = nil, duration: Double? = nil) {
        self.title = title
        self.entryPath = entryPath
        self.start = start
        self.duration = duration
    }
}

public struct LocalAudiobookInfo: Equatable, Sendable {
    public var title: String
    public var author: String
    public var chapters: [LocalAudiobookChapter]
    public var totalDuration: Double?
    public var coverData: Data?
    public var isArchive: Bool
}

public enum LocalAudiobookError: Error, LocalizedError, Equatable, Sendable {
    case invalidFileType
    case cannotReadArchive
    case noAudioFound
    case cannotReadAudio
    case extractionFailed

    public var errorDescription: String? {
        switch self {
        case .invalidFileType: "不支持的音频格式"
        case .cannotReadArchive: "无法读取这个音频压缩包，文件可能已损坏或加了密码"
        case .noAudioFound: "这个压缩包里没有音频文件"
        case .cannotReadAudio: "无法读取这个音频文件，文件可能已损坏"
        case .extractionFailed: "音频解压失败"
        }
    }
}

// MARK: - Local audiobook
//
// 本地有声书：单个音频文件（mp3 / m4a / m4b / aac / flac / wav）原样存进书库；装着音频的 ZIP 也原样存，
// 扩展名改成 `.audiobook`（书库里的 `.zip` 是漫画，按扩展名就能分清，书架不用每次打开压缩包看内容），
// 播放到哪一章才把那一个音频解压到缓存里。
//
// 书架上这类书按「章」记进度：`durChapterIndex` 是第几章（压缩包里的第几个音频，或文件里的第几个章节标记），
// `durChapterPos` 是这一章里播到的毫秒数。

public enum LocalAudiobook {
    public static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "flac", "wav"]
    /// 书库里装着音频的压缩包的扩展名。
    public static let archiveExtension = "audiobook"
    private static let coverImageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic"]
    /// 封面图片的上限。
    private static let coverSizeLimit: UInt64 = 20 * 1_024 * 1_024

    /// 书库里存的有声书文件。
    public static var storedExtensions: Set<String> {
        audioExtensions.union([archiveExtension])
    }

    public static func isAudiobook(_ url: URL) -> Bool {
        url.isFileURL && storedExtensions.contains(url.pathExtension.lowercased())
    }

    /// 书架上的这本书是不是本地有声书。
    public static func isAudiobook(_ book: Book) -> Bool {
        guard book.origin == "local", let url = URL(string: book.bookUrl) else { return false }
        return isAudiobook(url)
    }

    public static func fileURL(of book: Book) -> URL? {
        guard isAudiobook(book) else { return nil }
        return URL(string: book.bookUrl)
    }

    /// 这个文件是压缩包（导入前的 `.zip`，或书库里的 `.audiobook`）。
    static func isArchive(_ url: URL) -> Bool {
        let fileExtension = url.pathExtension.lowercased()
        return fileExtension == archiveExtension || fileExtension == "zip"
    }

    /// 是不是音频条目：音频扩展名，不在 `__MACOSX` 或隐藏文件夹里，本身也不是隐藏文件。
    public static func isAudioEntryPath(_ path: String) -> Bool {
        isVisibleFile(path) && audioExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    private static func isVisibleFile(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let filename = components.last, !filename.hasPrefix(".") else { return false }
        return !components.contains { $0.hasPrefix(".") || $0 == "__MACOSX" }
    }

    /// ZIP 里有没有音频（不是 ZIP、打不开时为 false）。漫画包里夹着音频时按有声书算（和 Yuedu 一样先看音频）。
    public static func containsAudio(_ url: URL) -> Bool {
        guard let archive = try? Archive(url: url, accessMode: .read) else { return false }
        for entry in archive where entry.type == .file {
            if isAudioEntryPath(LocalMangaArchive.decodedPath(entry)) { return true }
        }
        return false
    }

    /// 压缩包里的音频，按完整路径自然排序（「2.mp3」在「10.mp3」前面）。
    public static func audioEntryPaths(in url: URL) throws -> [String] {
        try audioEntries(in: openArchive(url)).map(\.path)
    }

    private static func openArchive(_ url: URL) throws -> Archive {
        guard isArchive(url) else { throw LocalAudiobookError.invalidFileType }
        do { return try Archive(url: url, accessMode: .read) }
        catch { throw LocalAudiobookError.cannotReadArchive }
    }

    private static func namedEntries(in archive: Archive) -> [(entry: Entry, path: String)] {
        var result: [(entry: Entry, path: String)] = []
        var seen = Set<String>()
        for entry in archive where entry.type == .file {
            let path = LocalMangaArchive.decodedPath(entry)
            // 路径重复时第一个算数。
            if seen.insert(path).inserted { result.append((entry, path)) }
        }
        return result
    }

    private static func audioEntries(in archive: Archive) -> [(entry: Entry, path: String)] {
        namedEntries(in: archive)
            .filter { isAudioEntryPath($0.path) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    // MARK: 读取信息

    /// 书名、作者、章节、封面。单个文件：书名取文件里的标题，没有时用文件名；作者取艺术家。
    /// 压缩包：书名用文件名，每个音频一章，章名是音频的文件名。
    public static func inspect(url: URL, fallbackTitle: String? = nil) throws -> LocalAudiobookInfo {
        let filenameTitle = cleanTitle(fallbackTitle ?? url.deletingPathExtension().lastPathComponent)
        if isArchive(url) {
            let archive = try openArchive(url)
            let entries = namedEntries(in: archive)
            let audio = entries.filter { isAudioEntryPath($0.path) }
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            guard !audio.isEmpty else { throw LocalAudiobookError.noAudioFound }
            let chapters = audio.map { LocalAudiobookChapter(title: chapterTitle(forEntryPath: $0.path), entryPath: $0.path) }
            return LocalAudiobookInfo(title: filenameTitle.isEmpty ? "有声书" : filenameTitle, author: "",
                                      chapters: chapters, totalDuration: nil,
                                      coverData: coverImageData(in: archive, entries: entries), isArchive: true)
        }
        guard audioExtensions.contains(url.pathExtension.lowercased()) else { throw LocalAudiobookError.invalidFileType }
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw LocalAudiobookError.cannotReadAudio }
        let asset = AVURLAsset(url: url)
        // 没有音轨（不是音频、文件坏了）：不当有声书收。
        guard !asset.tracks(withMediaType: .audio).isEmpty else { throw LocalAudiobookError.cannotReadAudio }
        let metadata = asset.commonMetadata
        let duration = finiteSeconds(asset.duration)
        let embeddedTitle = stringValue(in: metadata, key: .commonKeyTitle) ?? ""
        let title = firstNonEmpty(filenameTitle.isEmpty ? nil : filenameTitle, embeddedTitle, "有声书")
        let author = firstNonEmpty(stringValue(in: metadata, key: .commonKeyArtist), stringValue(in: metadata, key: .commonKeyAuthor))
        return LocalAudiobookInfo(title: title, author: author,
                                  chapters: chapterMarkers(of: asset, totalDuration: duration, fallbackTitle: title),
                                  totalDuration: duration, coverData: artworkData(in: metadata), isArchive: false)
    }

    /// 书架记录：书名、作者、封面、每章一项。
    public static func report(url: URL, originalName: String) throws -> LocalBookImportReport {
        let stem = (originalName as NSString).deletingPathExtension
        let info = try inspect(url: url, fallbackTitle: stem.isEmpty ? nil : stem)
        var book = Book(bookUrl: url.absoluteString, name: info.title, author: info.author, origin: "local")
        book.originName = originalName
        book.canUpdate = false
        // 书架按音频书显示（类型位：音频 32）。
        book.type = 32
        if let cover = info.coverData.flatMap(LocalFixedPageBook.thumbnail(from:)) {
            book.coverUrl = "data:image/png;base64,\(cover.base64EncodedString())"
        }
        let chapters = bookChapters(bookUrl: book.bookUrl, info: info)
        book.totalChapterNum = chapters.count
        book.latestChapterTitle = chapters.last?.title
        return LocalBookImportReport(book: book, chapters: chapters)
    }

    public static func bookChapters(bookUrl: String, info: LocalAudiobookInfo) -> [BookChapter] {
        info.chapters.enumerated().map { index, chapter in
            BookChapter(url: "audio:\(index)", title: chapter.title, bookUrl: bookUrl, index: index)
        }
    }

    public static func coverThumbnail(at url: URL) -> Data? {
        guard let info = try? inspect(url: url) else { return nil }
        return info.coverData.flatMap(LocalFixedPageBook.thumbnail(from:))
    }

    /// 导入时这个文件按有声书存，存成什么扩展名：音频文件照旧；装着音频的 ZIP 存成 `.audiobook`；不是有声书时为 nil。
    /// 改了扩展名的 EPUB（.zip）不算（先按 EPUB 导入）。
    public static func storedExtension(forImporting source: URL) -> String? {
        let fileExtension = source.pathExtension.lowercased()
        if audioExtensions.contains(fileExtension) || fileExtension == archiveExtension { return fileExtension }
        if fileExtension == "zip", !LocalMangaArchive.isEPUBContainer(source), containsAudio(source) { return archiveExtension }
        return nil
    }

    /// 导入前检查文件能不能读。
    public static func validate(_ url: URL) throws {
        _ = try inspect(url: url)
    }

    // MARK: 播放

    /// 把压缩包里的一个音频解压到 `destination`（已有时覆盖）。
    public static func extractEntry(_ path: String, from archiveURL: URL, to destination: URL) throws {
        let archive = try openArchive(archiveURL)
        guard let entry = namedEntries(in: archive).first(where: { $0.path == path })?.entry else {
            throw LocalAudiobookError.noAudioFound
        }
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: destination)
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = destination.appendingPathExtension("part")
        try? fileManager.removeItem(at: partial)
        do {
            _ = try archive.extract(entry, to: partial, skipCRC32: true)
            try fileManager.moveItem(at: partial, to: destination)
        } catch {
            try? fileManager.removeItem(at: partial)
            throw LocalAudiobookError.extractionFailed
        }
    }

    /// 单个文件里第 `time` 秒在第几章（按章节标记的开始时间）。
    public static func chapterIndex(forTime time: Double, chapters: [LocalAudiobookChapter]) -> Int {
        var best = 0
        for (index, chapter) in chapters.enumerated() {
            if let start = chapter.start, start <= time + 0.01 { best = index }
        }
        return best
    }

    /// 「1:02:03」或「02:03」。
    public static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "--:--" }
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%02d:%02d", minutes, secs)
    }

    // MARK: 元数据

    /// m4b / m4a 的章节标记；没有标记时整本一章。
    static func chapterMarkers(of asset: AVAsset, totalDuration: Double?, fallbackTitle: String) -> [LocalAudiobookChapter] {
        let locales = asset.availableChapterLocales
        guard let locale = locales.first else { return [LocalAudiobookChapter(title: fallbackTitle)] }
        let groups = asset.chapterMetadataGroups(withTitleLocale: locale, containingItemsWithCommonKeys: [.commonKeyTitle])
        let sorted = groups
            .compactMap { group -> (group: AVTimedMetadataGroup, start: Double)? in
                guard let start = finiteSeconds(group.timeRange.start) else { return nil }
                return (group, max(0, start))
            }
            .sorted { $0.start < $1.start }
        guard !sorted.isEmpty else { return [LocalAudiobookChapter(title: fallbackTitle)] }
        return sorted.enumerated().map { index, item in
            let nextStart = sorted.indices.contains(index + 1) ? sorted[index + 1].start : nil
            let end = nextStart ?? totalDuration ?? finiteSeconds(item.group.timeRange.end)
            let duration = end.map { max(0, $0 - item.start) }
            let title = firstNonEmpty(stringValue(in: item.group.items, key: .commonKeyTitle), "第 \(index + 1) 章")
            return LocalAudiobookChapter(title: cleanTitle(title).isEmpty ? "第 \(index + 1) 章" : cleanTitle(title),
                                         start: item.start, duration: duration.flatMap { $0 > 0 ? $0 : nil })
        }
    }

    /// 压缩包里的封面：优先叫 cover / folder / front 的图片，否则路径排在最前面的图片。
    private static func coverImageData(in archive: Archive, entries: [(entry: Entry, path: String)]) -> Data? {
        let images = entries.filter {
            isVisibleFile($0.path) && coverImageExtensions.contains(($0.path as NSString).pathExtension.lowercased())
                && $0.entry.uncompressedSize <= coverSizeLimit
        }
        let preferred = images.first { item in
            let name = ((item.path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
            return ["cover", "folder", "front", "封面"].contains(name)
        }
        guard let cover = preferred ?? images.min(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) else {
            return nil
        }
        var data = Data()
        guard (try? archive.extract(cover.entry, skipCRC32: true) { data.append($0) }) != nil else { return nil }
        return data
    }

    private static func chapterTitle(forEntryPath path: String) -> String {
        let title = cleanTitle(((path as NSString).deletingPathExtension as NSString).lastPathComponent)
        return title.isEmpty ? "未命名" : title
    }

    static func cleanTitle(_ title: String) -> String {
        // 没有文件名的分享内容会用生成的名字暂存；纯 UUID 不是书名。
        guard UUID(uuidString: title) == nil else { return "" }
        return title
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n-,"))
    }

    private static func stringValue(in metadata: [AVMetadataItem], key: AVMetadataKey) -> String? {
        guard let item = metadata.first(where: { $0.commonKey == key }) else { return nil }
        let value = (item.value(forKey: "stringValue") as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    private static func artworkData(in metadata: [AVMetadataItem]) -> Data? {
        guard let item = metadata.first(where: { $0.commonKey == .commonKeyArtwork }) else { return nil }
        return item.value(forKey: "dataValue") as? Data
    }

    private static func finiteSeconds(_ time: CMTime) -> Double? {
        let seconds = time.seconds
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    private static func firstNonEmpty(_ values: String?...) -> String {
        for value in values {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }
}

/// 没有扩展名的音频文件（聊天软件的缓存名等）按文件头认出格式。
public enum LocalAudiobookSniffer {
    public static func audioExtension(header data: Data) -> String? {
        let bytes = [UInt8](data.prefix(16))
        guard bytes.count >= 12 else { return nil }
        // ID3 标签开头的 MP3。
        if bytes.starts(with: [0x49, 0x44, 0x33]) { return "mp3" }
        if bytes.starts(with: [0x66, 0x4C, 0x61, 0x43]) { return "flac" }
        // RIFF....WAVE
        if bytes.starts(with: [0x52, 0x49, 0x46, 0x46]), Array(bytes[8..<12]) == [0x57, 0x41, 0x56, 0x45] { return "wav" }
        // MP4 容器：....ftypM4A / M4B（视频的 mp4 不算）。
        if Array(bytes[4..<8]) == [0x66, 0x74, 0x79, 0x70] {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self)
            if brand.hasPrefix("M4B") { return "m4b" }
            if brand.hasPrefix("M4A") { return "m4a" }
        }
        return nil
    }
}

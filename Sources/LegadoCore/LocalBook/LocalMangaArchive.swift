// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Core/Comic/LocalMangaArchive.swift (archive index, page selection and order, ComicInfo.xml,
// the shared reader that keeps the open archive for the reading session); adapted for 墨卷 (Legado iOS):
// ZIPFoundation 0.9.20 synchronous API, GB18030 entry names, one chapter per sub-folder.
// See THIRD_PARTY_NOTICES.md.

import CoreFoundation
import CoreGraphics
import Foundation
import ImageIO
import ZIPFoundation

/// 固定页书（漫画、PDF）里的一个跳转点：目录里的一项，指向全书的某一页。
public struct LocalFixedPageSection: Codable, Equatable, Hashable, Sendable {
    public var title: String
    /// 这一节第一页在全书里的下标（从 0 开始）。
    public var startPage: Int

    public init(title: String, startPage: Int) {
        self.title = title
        self.startPage = startPage
    }
}

/// `ComicInfo.xml`（ComicRack 格式）里的字段。
public struct LocalMangaComicInfo: Equatable, Sendable {
    public var title: String?
    public var series: String?
    public var number: String?
    public var volume: Int?
    public var summary: String?
    public var writer: String?
    public var penciller: String?
    public var manga: String?

    public init(title: String? = nil, series: String? = nil, number: String? = nil, volume: Int? = nil,
                summary: String? = nil, writer: String? = nil, penciller: String? = nil, manga: String? = nil) {
        self.title = title
        self.series = series
        self.number = number
        self.volume = volume
        self.summary = summary
        self.writer = writer
        self.penciller = penciller
        self.manga = manga
    }
}

public struct LocalMangaImportInfo: Equatable, Sendable {
    public let title: String
    public let author: String
    public let summary: String?
    public let pageCount: Int
    /// 图片分在两个以上文件夹里时每个文件夹一章；只有一个文件夹时为空。
    public let chapters: [LocalFixedPageSection]
    public let comicInfo: LocalMangaComicInfo?
}

public enum LocalMangaArchiveError: Error, LocalizedError, Equatable, Sendable {
    case invalidFileType
    case cannotReadArchive
    case noImagesFound

    public var errorDescription: String? {
        switch self {
        case .invalidFileType: "不支持的漫画格式，只能导入 CBZ / ZIP 漫画"
        case .cannotReadArchive: "无法读取这个压缩包，文件可能已损坏或加了密码"
        case .noImagesFound: "这个 ZIP 里没有可读的图片"
        }
    }
}

// MARK: - Local comic archive
//
// 本地漫画就是导入的压缩包本身：.cbz / .zip 原样存在书库里，阅读时按页从压缩包里读出那一张图，
// 不解压到磁盘。ZIP 有中央目录，可以随机读取单个条目。

public enum LocalMangaArchive {
    public static let allowedArchiveExtensions: Set<String> = ["cbz", "zip"]
    public static let allowedImageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic", "avif"]
    /// 单张图片的上限，防止损坏的条目头要求读几个 G。
    static let entrySizeLimit: UInt64 = 128 * 1_024 * 1_024

    public static func supports(_ url: URL) -> Bool {
        allowedArchiveExtensions.contains(url.pathExtension.lowercased())
    }

    /// 条目路径：标了 UTF-8 的照用；没标的先按 UTF-8 解，解不出再按 GB18030（Windows 中文系统打的包），最后用 CP437。
    static func decodedPath(_ entry: Entry) -> String {
        let utf8 = entry.path(using: .utf8)
        let decoded: String
        if !utf8.isEmpty {
            decoded = utf8
        } else {
            let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            let chinese = entry.path(using: gb18030)
            decoded = chinese.isEmpty ? entry.path : chinese
        }
        return decoded.replacingOccurrences(of: "\\", with: "/")
    }

    /// 是不是漫画页：图片扩展名，不在 `__MACOSX` 或任何隐藏文件夹里，本身也不是隐藏文件（`._xxx.jpg` 等）。
    public static func isImageEntryPath(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let filename = components.last, !filename.hasPrefix(".") else { return false }
        guard !components.contains(where: { $0.hasPrefix(".") || $0 == "__MACOSX" }) else { return false }
        return allowedImageExtensions.contains((filename as NSString).pathExtension.lowercased())
    }

    /// 页面顺序：按完整路径自然排序（「2.jpg」在「10.jpg」前面）。
    public static func sortedImagePaths(_ paths: [String]) -> [String] {
        paths.filter(isImageEntryPath).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// 压缩包里有没有漫画页（不是 ZIP、打不开时也返回 false）。
    public static func containsImages(_ url: URL) -> Bool {
        guard let archive = try? Archive(url: url, accessMode: .read) else { return false }
        for entry in archive where entry.type == .file {
            if isImageEntryPath(decodedPath(entry)) { return true }
        }
        return false
    }

    /// 压缩包其实是一本 EPUB（有 `mimetype` = application/epub+zip），比如改了扩展名的 .zip。
    public static func isEPUBContainer(_ url: URL) -> Bool {
        guard let archive = try? Archive(url: url, accessMode: .read), let entry = archive["mimetype"],
              entry.uncompressedSize < 256 else { return false }
        var data = Data()
        guard (try? archive.extract(entry) { data.append($0) }) != nil else { return false }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "application/epub+zip"
    }

    /// 旧版本把 CBZ / ZIP 漫画导入时转成的 EPUB（每页一张图，带 `OPS/style/comic.css`）。
    /// 重新导入原来的漫画文件时，书架上这条旧记录接到新文件上，进度保留。
    public static func isLegacyComicEPUB(_ url: URL) -> Bool {
        guard url.isFileURL, url.pathExtension.lowercased() == "epub",
              let archive = try? Archive(url: url, accessMode: .read) else { return false }
        return archive["OPS/style/comic.css"] != nil
    }

    /// 打开压缩包，读出全部漫画页。没有图片时抛出 `noImagesFound`。
    static func open(_ url: URL) throws -> LocalMangaArchiveIndex {
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) }
        catch { throw LocalMangaArchiveError.cannotReadArchive }
        var entriesByPath: [String: Entry] = [:]
        for entry in archive where entry.type == .file {
            let path = decodedPath(entry)
            // 路径重复时第一个算数（和 `Archive.subscript` 一样）。
            if entriesByPath[path] == nil { entriesByPath[path] = entry }
        }
        let imagePaths = sortedImagePaths(Array(entriesByPath.keys))
        guard !imagePaths.isEmpty else { throw LocalMangaArchiveError.noImagesFound }
        return LocalMangaArchiveIndex(url: url, archive: archive, entriesByPath: entriesByPath, imagePaths: imagePaths)
    }

    /// 书名、作者、页数、分章。书名：ComicInfo 的 Series / Title，没有时用文件名；作者：Writer / Penciller。
    public static func inspect(url: URL, fallbackTitle: String? = nil) throws -> LocalMangaImportInfo {
        guard supports(url) else { throw LocalMangaArchiveError.invalidFileType }
        let index = try open(url)
        let comicInfo = index.comicInfo()
        let filenameTitle = cleanTitle(fallbackTitle ?? url.deletingPathExtension().lastPathComponent)
        let title = firstNonEmpty(comicInfo?.series, comicInfo?.title, filenameTitle, url.deletingPathExtension().lastPathComponent)
        let author = firstNonEmpty(comicInfo?.writer, comicInfo?.penciller)
        let summary = firstNonEmpty(comicInfo?.summary)
        return LocalMangaImportInfo(
            title: title,
            author: author,
            summary: summary.isEmpty ? nil : summary,
            pageCount: index.imagePaths.count,
            chapters: chapters(forImagePaths: index.imagePaths),
            comicInfo: comicInfo
        )
    }

    /// 封面：第一页的图片数据。
    public static func coverImageData(from url: URL) -> Data? {
        guard let index = try? open(url), let first = index.imagePaths.first else { return nil }
        return try? index.data(forEntryPath: first)
    }

    /// 分章：图片分在两个以上文件夹里时，每个文件夹一章，章名是文件夹路径（去掉所有页面共同的上层文件夹）。
    public static func chapters(forImagePaths paths: [String]) -> [LocalFixedPageSection] {
        let folders = paths.map { ($0 as NSString).deletingLastPathComponent }
        var order: [String] = []
        var firstPage: [String: Int] = [:]
        for (index, folder) in folders.enumerated() where firstPage[folder] == nil {
            firstPage[folder] = index
            order.append(folder)
        }
        guard order.count > 1 else { return [] }
        let common = commonFolder(order)
        return order.map { folder in
            var title = folder
            if !common.isEmpty, title.hasPrefix(common + "/") { title = String(title.dropFirst(common.count + 1)) }
            if title == common { title = "" }
            title = title.replacingOccurrences(of: "/", with: " / ")
            if title.isEmpty { title = "未分章" }
            return LocalFixedPageSection(title: title, startPage: firstPage[folder] ?? 0)
        }
    }

    private static func commonFolder(_ folders: [String]) -> String {
        guard var prefix = folders.first?.split(separator: "/").map(String.init) else { return "" }
        for folder in folders.dropFirst() {
            let parts = folder.split(separator: "/").map(String.init)
            var count = 0
            while count < prefix.count, count < parts.count, prefix[count] == parts[count] { count += 1 }
            prefix = Array(prefix.prefix(count))
        }
        return prefix.joined(separator: "/")
    }

    static func firstNonEmpty(_ values: String?...) -> String {
        for value in values {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    private static func cleanTitle(_ title: String) -> String {
        title
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n-,"))
    }
}

// MARK: - Archive index

/// 打开的漫画压缩包：中央目录读一次，建好路径表和按阅读顺序排好的页面。读一页就是读一个条目。
/// 只在一个地方使用（同步函数里，或 `LocalMangaArchiveReader` 里），不跨线程共享。
struct LocalMangaArchiveIndex {
    let url: URL
    let archive: Archive
    let entriesByPath: [String: Entry]
    let imagePaths: [String]

    /// 一个条目解压后的数据，只在内存里。
    func data(forEntryPath path: String) throws -> Data {
        guard let entry = entriesByPath[path], entry.uncompressedSize <= LocalMangaArchive.entrySizeLimit else {
            throw LocalMangaArchiveError.cannotReadArchive
        }
        var data = Data(capacity: Int(clamping: min(entry.uncompressedSize, 32 << 20)))
        do {
            _ = try archive.extract(entry, skipCRC32: true) { data.append($0) }
        } catch {
            throw LocalMangaArchiveError.cannotReadArchive
        }
        return data
    }

    /// 图片的像素尺寸（已按 EXIF 方向转正），只读条目开头的一小段；读不出时再读整张。
    /// 每读一块（16 KB）就试着读尺寸，读到就停：打开「自动切分双页大图」时要量全书每一页，
    /// 以前每页固定解压 128 KB，几百页的漫画打开要等好几秒。
    func imagePixelSize(forEntryPath path: String) -> CGSize? {
        guard let entry = entriesByPath[path], entry.uncompressedSize <= LocalMangaArchive.entrySizeLimit else { return nil }
        var head = Data()
        var found: CGSize?
        do {
            _ = try archive.extract(entry, skipCRC32: true) { chunk in
                head.append(chunk)
                if let size = Self.pixelSize(of: head) {
                    found = size
                    throw HeaderComplete()
                }
                if head.count >= 128 * 1_024 { throw HeaderComplete() }
            }
        } catch is HeaderComplete {
        } catch {
            return nil
        }
        if let size = found ?? Self.pixelSize(of: head) { return size }
        guard head.count >= 128 * 1_024, let whole = try? data(forEntryPath: path) else { return nil }
        return Self.pixelSize(of: whole)
    }

    private struct HeaderComplete: Error {}

    static func pixelSize(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// `ComicInfo.xml`：大多数压缩包没有，这不算错误。
    func comicInfo() -> LocalMangaComicInfo? {
        guard let path = entriesByPath.keys
            .filter({ !$0.contains("__MACOSX") && $0.lowercased().hasSuffix("comicinfo.xml") })
            .min(by: { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }),
            let entry = entriesByPath[path], entry.uncompressedSize < 1_000_000,
            let data = try? data(forEntryPath: path)
        else { return nil }
        return LocalMangaComicInfoParser.parse(data)
    }
}

// MARK: - Reader

/// 正在读的漫画的压缩包，整个阅读期间保持打开：翻一页只读一个条目，不重新打开、重新扫中央目录。
/// 同时只保留一本书（打开另一本时换掉）。读出的图片不落盘，解码后的页面在阅读器的内存缓存里。
public actor LocalMangaArchiveReader {
    public static let shared = LocalMangaArchiveReader()

    private var current: LocalMangaArchiveIndex?

    public init() {}

    /// 按阅读顺序排好的全部页面（条目路径）。
    public func imageEntryPaths(in archiveURL: URL) throws -> [String] {
        try index(for: archiveURL).imagePaths
    }

    /// 分章（每个文件夹一章；只有一个文件夹时为空）。
    public func chapters(in archiveURL: URL) throws -> [LocalFixedPageSection] {
        LocalMangaArchive.chapters(forImagePaths: try index(for: archiveURL).imagePaths)
    }

    /// 一页图片的像素尺寸（「自动切分双页大图」判断宽图用），只读条目开头。
    public func imagePixelSize(entryPath: String, in archiveURL: URL) throws -> CGSize? {
        try Task.checkCancellation()
        return try index(for: archiveURL).imagePixelSize(forEntryPath: entryPath)
    }

    public func data(entryPath: String, in archiveURL: URL) throws -> Data {
        try Task.checkCancellation()
        return try index(for: archiveURL).data(forEntryPath: entryPath)
    }

    /// 关掉阅读器后放掉打开的压缩包。
    public func close() {
        current = nil
    }

    private func index(for archiveURL: URL) throws -> LocalMangaArchiveIndex {
        if let current, current.url.standardizedFileURL == archiveURL.standardizedFileURL { return current }
        let opened = try LocalMangaArchive.open(archiveURL)
        current = opened
        return opened
    }
}

// MARK: - ComicInfo.xml

private final class LocalMangaComicInfoParser: NSObject, XMLParserDelegate {
    private var currentValue = ""
    private var info = LocalMangaComicInfo()

    static func parse(_ data: Data) -> LocalMangaComicInfo? {
        let delegate = LocalMangaComicInfoParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        return delegate.info
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentValue = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentValue += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = currentValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
            switch elementName {
            case "Title": info.title = value
            case "Series": info.series = value
            case "Number": info.number = value
            case "Volume": info.volume = Int(value)
            case "Summary": info.summary = value
            case "Writer": info.writer = value
            case "Penciller": info.penciller = value
            case "Manga": info.manga = value
            default: break
            }
        }
        currentValue = ""
    }
}

import Foundation
import ImageIO

/// 固定页本地书：CBZ / ZIP 漫画和 PDF。原文件原样存进书库（不再转成 EPUB），用固定页阅读器（漫画阅读器）一页一页地读。
///
/// 书架上这类书以「页」为单位记录进度：`durChapterIndex` 是全书的页码（从 0 开始），`totalChapterNum` 是总页数，
/// `durChapterTitle` 是「章名 · 第 n 页」。这样书架上的进度条、「x 章未读」、已读完等不用改就按页计算。
/// 目录（漫画的子文件夹、PDF 的书签）只是阅读器里的跳转点。
public enum LocalFixedPageBook {
    public enum Kind: String, Sendable {
        case comic
        case pdf
    }

    public static var extensions: Set<String> {
        LocalMangaArchive.allowedArchiveExtensions.union(LocalPDFArchive.allowedExtensions)
    }

    public static func kind(of url: URL) -> Kind? {
        guard url.isFileURL else { return nil }
        let fileExtension = url.pathExtension.lowercased()
        if LocalMangaArchive.allowedArchiveExtensions.contains(fileExtension) { return .comic }
        if LocalPDFArchive.allowedExtensions.contains(fileExtension) { return .pdf }
        return nil
    }

    public static func isFixedPage(_ url: URL) -> Bool {
        kind(of: url) != nil
    }

    /// 书架上的这本书是不是固定页书（本地书，文件是 .cbz / .zip / .pdf）。
    public static func isFixedPage(_ book: Book) -> Bool {
        guard book.origin == "local", let url = URL(string: book.bookUrl) else { return false }
        return isFixedPage(url)
    }

    public static func fileURL(of book: Book) -> URL? {
        guard isFixedPage(book) else { return nil }
        return URL(string: book.bookUrl)
    }

    /// 导入前检查文件能不能读：ZIP 里要有图片，PDF 要能打开、没有密码。失败时抛出带中文说明的错误。
    public static func validate(_ url: URL) throws {
        switch kind(of: url) {
        case .comic: _ = try LocalMangaArchive.inspect(url: url)
        case .pdf: _ = try LocalPDFArchive.openDocument(at: url)
        case nil: throw LocalBookError.unsupportedFormat
        }
    }

    public struct Document: Sendable, Equatable {
        public var kind: Kind
        public var title: String
        public var author: String
        public var summary: String?
        public var pageCount: Int
        public var sections: [LocalFixedPageSection]
    }

    public static func inspect(url: URL, fallbackTitle: String? = nil) throws -> Document {
        switch kind(of: url) {
        case .comic:
            let info = try LocalMangaArchive.inspect(url: url, fallbackTitle: fallbackTitle)
            return Document(kind: .comic, title: info.title, author: info.author, summary: info.summary,
                            pageCount: info.pageCount, sections: info.chapters)
        case .pdf:
            let info = try LocalPDFArchive.inspect(url: url, fallbackTitle: fallbackTitle)
            return Document(kind: .pdf, title: info.title, author: info.author, summary: nil,
                            pageCount: info.pageCount, sections: info.sections)
        case nil:
            throw LocalBookError.unsupportedFormat
        }
    }

    /// 书架记录：书名、作者、封面（第一页缩略图）、每页一项的「章节」。
    public static func report(url: URL, originalName: String) throws -> LocalBookImportReport {
        let stem = (originalName as NSString).deletingPathExtension
        let document = try inspect(url: url, fallbackTitle: stem.isEmpty ? nil : stem)
        var book = Book(bookUrl: url.absoluteString, name: document.title, author: document.author, origin: "local")
        book.originName = originalName
        book.canUpdate = false
        if let summary = document.summary { book.intro = summary }
        if let cover = coverThumbnail(at: url) {
            book.coverUrl = "data:image/png;base64,\(cover.base64EncodedString())"
        }
        let chapters = pageChapters(bookUrl: book.bookUrl, document: document)
        book.totalChapterNum = chapters.count
        book.latestChapterTitle = chapters.last?.title
        return LocalBookImportReport(book: book, chapters: chapters)
    }

    /// 每页一项，标题见 `pageTitle`。
    public static func pageChapters(bookUrl: String, document: Document) -> [BookChapter] {
        (0..<max(document.pageCount, 0)).map { page in
            BookChapter(url: "page:\(page)", title: pageTitle(page: page, document: document), bookUrl: bookUrl, index: page)
        }
    }

    /// 「章名 · 第 n 页」：漫画按章内页码，PDF 按全书页码；章的第一页就是章名；没有目录时是「第 n 页」。
    public static func pageTitle(page: Int, kind: Kind, sections: [LocalFixedPageSection]) -> String {
        guard let index = sectionIndex(forPage: page, sections: sections) else { return "第 \(page + 1) 页" }
        let section = sections[index]
        let title = section.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return "第 \(page + 1) 页" }
        if page == section.startPage { return title }
        let number = kind == .comic ? page - section.startPage + 1 : page + 1
        return "\(title) · 第 \(number) 页"
    }

    public static func pageTitle(page: Int, document: Document) -> String {
        pageTitle(page: page, kind: document.kind, sections: document.sections)
    }

    // MARK: 目录跳转

    /// `page` 所在的那一节（目录里的下标）：开始页不晚于 `page` 的节里开始得最晚的那个，同一页开始的取目录里靠后的。
    /// 在第一节开始之前（PDF 的封面、前言常常不在书签里）返回 nil。PDF 的书签不一定按页码排序，这里不依赖顺序。
    public static func sectionIndex(forPage page: Int, sections: [LocalFixedPageSection]) -> Int? {
        var best: Int?
        for (index, section) in sections.enumerated() where section.startPage <= page {
            if let current = best, sections[current].startPage > section.startPage { continue }
            best = index
        }
        return best
    }

    /// 「下一章」跳到的页：`page` 之后最近的一节的开始页；后面没有节时为 nil。
    /// 在第一节之前时跳到第一节（以前会跳过第一节直接到第二节）。
    public static func nextSectionStart(after page: Int, sections: [LocalFixedPageSection]) -> Int? {
        sections.map(\.startPage).filter { $0 > page }.min()
    }

    /// 「上一章」跳到的页：已经过了这一节的开头时回到这一节开头，否则到上一节开头；前面没有节时为 nil。
    public static func previousSectionStart(before page: Int, sections: [LocalFixedPageSection]) -> Int? {
        sections.map(\.startPage).filter { $0 < page }.max()
    }

    // MARK: 按需画页（PDF）的位图上限

    /// 按需画出的一页（PDF）最多多少像素（宽 × 高）。宽度已经限制在 2000 像素以内，
    /// 但很细长的页（长条图、整卷收据）放大后高度没有上限，一页就能到几百 MB，这里再按总像素限一次：
    /// 600 万像素约 24 MB，A4 页 2000 像素宽（约 566 万像素）不受影响。
    public static let maxRasterPixelCount: Double = 6_000_000
    /// 一页最高多少像素（Core Graphics 位图再高也画得出来，但细长页按总像素缩小后仍可能很高）。
    public static let maxRasterPixelHeight: Double = 16_384

    /// 把 `pointWidth` × `pointHeight` 点的页面按每点 `scale` 像素画时实际用的缩放：
    /// 超过总像素或高度上限时等比缩小（图片的点尺寸不变，只是每点像素少了，显示位置、大小都不变）。
    public static func cappedRasterScale(pointWidth: Double, pointHeight: Double, scale: Double,
                                         maxPixelCount: Double = maxRasterPixelCount,
                                         maxPixelHeight: Double = maxRasterPixelHeight) -> Double {
        guard pointWidth > 0, pointHeight > 0, scale > 0, maxPixelCount > 0, maxPixelHeight > 0 else { return scale }
        var capped = scale
        let pixels = pointWidth * scale * pointHeight * scale
        if pixels > maxPixelCount {
            capped = scale * (maxPixelCount / pixels).squareRoot()
        }
        if pointHeight * capped > maxPixelHeight {
            capped = maxPixelHeight / pointHeight
        }
        return capped
    }

    /// 放大重画时最宽画到多少点：既不超过 `maxPixelWidth` 像素宽，按页面高宽比（`aspectRatio` = 高 / 宽）也不超过总像素和高度上限。
    public static func maxRasterPointWidth(aspectRatio: Double, scale: Double, maxPixelWidth: Double) -> Double {
        guard scale > 0 else { return 0 }
        var pixelWidth = maxPixelWidth
        if aspectRatio > 0 {
            pixelWidth = min(pixelWidth, (maxRasterPixelCount / aspectRatio).squareRoot(), maxRasterPixelHeight / aspectRatio)
        }
        return pixelWidth / scale
    }

    // MARK: 解码尺寸

    /// 解码一页图片时最长边最多多少像素（ImageIO 缩略图解码的上限）。
    /// 不裁边：缩到显示宽度；图本来就不比显示宽时按原尺寸。
    /// 裁边：先按显示宽度的 2.5 倍解码再找边框（裁边最多裁掉 60%，裁完仍不比显示宽度窄），
    /// 以前裁边时整张按原尺寸解码，上万像素的扫描图一页就要几百 MB。
    /// 尺寸未知或显示宽度未知时按原尺寸。
    public static func decodeMaxPixelSize(pixelWidth: Double, pixelHeight: Double, wantedWidth: Double, cropBorders: Bool) -> Double {
        let original = max(pixelWidth, pixelHeight, 1)
        guard pixelWidth > 0, pixelHeight > 0, wantedWidth > 0 else { return original }
        let decodeWidth = cropBorders ? wantedWidth * 2.5 : wantedWidth
        guard pixelWidth > decodeWidth else { return original }
        return max(decodeWidth, (decodeWidth * pixelHeight / pixelWidth).rounded(.up))
    }

    /// 书架封面：第一页缩成长边 512 像素的 PNG。
    public static func coverThumbnail(at url: URL) -> Data? {
        switch kind(of: url) {
        case .comic:
            guard let data = LocalMangaArchive.coverImageData(from: url) else { return nil }
            return thumbnail(from: data)
        case .pdf:
            guard let data = LocalPDFArchive.coverImageData(from: url) else { return nil }
            return thumbnail(from: data)
        case nil:
            return nil
        }
    }

    static func thumbnail(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        return LocalPDFArchive.pngData(image)
    }
}

/// 按书库文件名存的附属数据：漫画 / PDF 这本书自己的阅读设置（UserDefaults）、有声书播放时解压的音频（Caches）。
/// 删书、给书库文件改名时一起清掉或跟着改名，以前只有书架长按删除会清，文件管理里删、左滑删都留着；
/// 改名后设置丢失、缓存变成没人管的垃圾；之后同名的新文件还会读到旧书的缓存音频。
public enum LocalBookArtifacts {
    static let fixedPageConfigurationPrefix = "fixedPage.configuration."

    /// 漫画 / PDF 这本书自己的阅读设置的键（按书库里的文件名：应用更新后沙盒路径会变，文件名不变）。
    public static func fixedPageConfigurationKey(forBookURL bookURL: String) -> String {
        let name = URL(string: bookURL)?.lastPathComponent ?? bookURL
        return fixedPageConfigurationPrefix + (name.isEmpty ? bookURL : name)
    }

    /// 书从书架上拿掉、文件删掉以后：清掉这本书的阅读设置和播放缓存。
    public static func remove(forBookURL bookURL: String, defaults: UserDefaults = .standard, cacheRoot: URL? = nil) {
        defaults.removeObject(forKey: fixedPageConfigurationKey(forBookURL: bookURL))
        defaults.removeObject(forKey: LocalAudiobook.creditsKey(forBookURL: bookURL))
        LocalAudiobook.removePlaybackCache(forBookURL: bookURL, root: cacheRoot)
    }

    /// 书库文件改了名：阅读设置跟着新名字走；播放缓存按章序号命名，直接删掉，播放时重新解压。
    public static func move(from oldBookURL: String, to newBookURL: String, defaults: UserDefaults = .standard, cacheRoot: URL? = nil) {
        let oldKey = fixedPageConfigurationKey(forBookURL: oldBookURL)
        let newKey = fixedPageConfigurationKey(forBookURL: newBookURL)
        guard oldKey != newKey else { return }
        if let data = defaults.data(forKey: oldKey) {
            defaults.set(data, forKey: newKey)
        } else {
            defaults.removeObject(forKey: newKey)
        }
        defaults.removeObject(forKey: oldKey)
        // 有声书的片头片尾设置同样跟着新名字走。
        let oldCredits = LocalAudiobook.creditsKey(forBookURL: oldBookURL)
        let newCredits = LocalAudiobook.creditsKey(forBookURL: newBookURL)
        if let value = defaults.string(forKey: oldCredits) {
            defaults.set(value, forKey: newCredits)
        } else {
            defaults.removeObject(forKey: newCredits)
        }
        defaults.removeObject(forKey: oldCredits)
        LocalAudiobook.removePlaybackCache(forBookURL: oldBookURL, root: cacheRoot)
        LocalAudiobook.removePlaybackCache(forBookURL: newBookURL, root: cacheRoot)
    }
}

// MARK: - 本地书身份（同名同作者的不同文件）

/// 书架上的本地书按「格式 + 原文件名」区分：同名同作者的 PDF、有声书、EPUB 等不同格式（或不同文件）可以同时在书架上；
/// 同一个文件（同格式、同原文件名，或内容完全一样）重新导入时接回原来那条记录。
public enum LocalBookIdentity {
    /// 本地书文件的格式：`txt`、`epub`（MOBI / Markdown / HTML / JSON 导入时已转成 EPUB）、`comic`（CBZ / ZIP）、`pdf`、
    /// `audio`（MP3 / M4A / M4B / AAC / FLAC / WAV / 装着音频的压缩包）；其它为小写扩展名。不是本地文件时为 nil。
    public static func format(ofFileURL url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let fileExtension = url.pathExtension.lowercased()
        if LocalMangaArchive.allowedArchiveExtensions.contains(fileExtension) { return "comic" }
        if LocalPDFArchive.allowedExtensions.contains(fileExtension) { return "pdf" }
        if LocalAudiobook.storedExtensions.contains(fileExtension) { return "audio" }
        return fileExtension.isEmpty ? "file" : fileExtension
    }

    public static func format(ofBookURL bookURL: String) -> String? {
        guard let url = URL(string: bookURL) else { return nil }
        return format(ofFileURL: url)
    }

    /// 导入时用的原文件名：书库里重名的副本会被改成「书名 (2).epub」，比较时去掉这个后缀，并统一大小写和 Unicode 组合形式。
    public static func originalStem(_ stem: String) -> String {
        var value = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasSuffix(")"), let open = value.range(of: " (", options: .backwards) {
            let digits = value[open.upperBound..<value.index(before: value.endIndex)]
            if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
                value = String(value[..<open.lowerBound])
            }
        }
        return value.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// 两个本地书文件名（不含扩展名）是不是同一个原文件。
    public static func sameOriginalFile(_ lhs: String, _ rhs: String) -> Bool {
        originalStem(lhs) == originalStem(rhs)
    }
}

extension Book {
    /// 本地书的格式（见 `LocalBookIdentity.format`）；书源书为 nil。
    public var localFormat: String? {
        guard origin == "local" else { return nil }
        return LocalBookIdentity.format(ofBookURL: bookUrl)
    }
}

extension Bookmark {
    /// 书签是不是这本书的：书名、作者相同；书签记了本地书格式时格式也要相同
    /// （同名同作者的 PDF 和有声书可以同时在书架上，页码书签不能出现在有声书里）。旧书签没有格式，照旧只按书名作者。
    public func belongs(to book: Book) -> Bool {
        guard bookName == book.name, bookAuthor == book.author else { return false }
        guard let bookFormat, let format = book.localFormat else { return true }
        return bookFormat == format
    }
}

// MARK: - 固定页阅读器的自定义点击区域（Yuedu「翻页区块编辑」）

/// 九宫格点击区域（从左上到右下 0…8，中间 4 固定是菜单）。动作编号和文字阅读页的「点击区域」相同，只收固定页能做的那几个。
public enum FixedPageTapZones {
    public static let none = -1
    public static let menu = 0
    public static let nextPage = 1
    public static let previousPage = 2
    public static let nextChapter = 3
    public static let previousChapter = 4
    public static let bookmark = 7
    public static let tableOfContents = 10

    /// 设置里能选的动作。
    public static let choices: [(Int, String)] = [
        (none, "无动作"), (menu, "菜单"), (nextPage, "下一页"), (previousPage, "上一页"),
        (nextChapter, "下一章"), (previousChapter, "上一章"), (bookmark, "添加 / 取消书签"), (tableOfContents, "目录")
    ]

    public static let zoneNames = ["左上", "上中", "右上", "左中", "中央", "右中", "左下", "下中", "右下"]

    /// 默认布局（和原来的九宫格一样）：从左到右时上 ← ← →，中 ← 菜单 →，下 ← → →；从右到左时左右对调。
    public static func defaultActions(isRTL: Bool) -> [Int] {
        let ltr = [previousPage, previousPage, nextPage, previousPage, menu, nextPage, previousPage, nextPage, nextPage]
        guard isRTL else { return ltr }
        return stride(from: 0, to: 9, by: 3).flatMap { Array(ltr[$0..<($0 + 3)].reversed()) }
    }

    /// 点在哪个格子里（0…8）；尺寸为 0 时为 nil。
    public static func zoneIndex(x: Double, y: Double, width: Double, height: Double) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let column = min(2, max(0, Int(x / width * 3)))
        let row = min(2, max(0, Int(y / height * 3)))
        return row * 3 + column
    }

    /// 存着的设置（逗号分隔）整理成 9 个动作：缺的、认不出的用默认值，中间总是菜单。
    public static func actions(from stored: String?, isRTL: Bool) -> [Int] {
        let defaults = defaultActions(isRTL: isRTL)
        let known = Set(choices.map { $0.0 })
        let parts = (stored ?? "").split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        var result = defaults
        for index in 0..<9 where index < parts.count {
            if let value = parts[index], known.contains(value) { result[index] = value }
        }
        result[4] = menu
        return result
    }

    public static func encode(_ actions: [Int]) -> String {
        actions.map(String.init).joined(separator: ",")
    }
}

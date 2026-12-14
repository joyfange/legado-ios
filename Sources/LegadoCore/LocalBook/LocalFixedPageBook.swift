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
        LocalAudiobook.removePlaybackCache(forBookURL: oldBookURL, root: cacheRoot)
        LocalAudiobook.removePlaybackCache(forBookURL: newBookURL, root: cacheRoot)
    }
}

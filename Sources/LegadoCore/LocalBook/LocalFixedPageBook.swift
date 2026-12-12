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
        guard let section = sections.last(where: { $0.startPage <= page }) else { return "第 \(page + 1) 页" }
        let title = section.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return "第 \(page + 1) 页" }
        if page == section.startPage { return title }
        let number = kind == .comic ? page - section.startPage + 1 : page + 1
        return "\(title) · 第 \(number) 页"
    }

    public static func pageTitle(page: Int, document: Document) -> String {
        pageTitle(page: page, kind: document.kind, sections: document.sections)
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

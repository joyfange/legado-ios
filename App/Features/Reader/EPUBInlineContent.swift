import CryptoKit
import Foundation
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// EPUB 用文字阅读页（和书源的书同一套排版、菜单）打开时，书里自带的图片放回正文原位置：
/// 把章节里的图片解出来存到缓存目录，正文里的「【插图 N】」换成 `<img src="file://…">`，
/// 阅读页按页面大小画出整张图（不会被截断），轻点可以全屏查看、双指缩放。
enum EPUBInlineContent {
    static let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("EPUBImages", isDirectory: true)

    private static let markerExpression = try? NSRegularExpression(pattern: #"【插图 (\d+)(?:：[^】\n]*)?】"#)

    /// 和 `LocalBookService.loadContent` 一样，只是 EPUB 正文里带上真正的图片。
    static func content(service: LocalBookService, book: Book, chapter: BookChapter) throws -> ChapterContentReport {
        var report = try service.loadContent(book: book, chapter: chapter)
        // 分部页、扉页（只有一个标题，或者标题和下一章在同一个文件里）解析出来是空的：
        // 以前显示「正文为空」，现在显示这一页的标题，翻过去就是下一章。
        if report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            report.content = "\n\n\n" + chapter.title
        }
        guard let url = URL(string: book.bookUrl), url.isFileURL, url.pathExtension.lowercased() == "epub",
              report.content.contains("【插图 "), let expression = markerExpression else { return report }
        guard let images = try? service.loadIllustrations(book: book, chapter: chapter), !images.isEmpty else { return report }
        let folder = directory.appendingPathComponent(key(book.bookUrl), isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var files: [Int: URL] = [:]
        for image in images {
            let file = folder.appendingPathComponent("\(chapter.index)-\(image.id).img")
            if !FileManager.default.fileExists(atPath: file.path) {
                try? image.data.write(to: file, options: .atomic)
            }
            if FileManager.default.fileExists(atPath: file.path) { files[image.id] = file }
        }
        let text = report.content as NSString
        var output = ""
        var cursor = 0
        for match in expression.matches(in: report.content, range: NSRange(location: 0, length: text.length)) {
            output += text.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let number = Int(text.substring(with: match.range(at: 1))) ?? 0
            if let file = files[number] {
                output += "<img src=\"\(file.absoluteString)\">"
            } else {
                output += text.substring(with: match.range)
            }
            cursor = NSMaxRange(match.range)
        }
        output += text.substring(from: cursor)
        report.content = output
        return report
    }

    static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

}

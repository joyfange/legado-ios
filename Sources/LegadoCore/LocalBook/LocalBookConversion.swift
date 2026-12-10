import Foundation

/// 导入时先转成 EPUB 的本地书格式：MOBI / AZW3 / AZW / PRC（Kindle）和 Markdown。
/// 转好的 EPUB 和真正的 EPUB 走同一条导入、阅读路径（同一个原生 EPUB 引擎），书架上的书名、作者、封面也从转出的 EPUB 里读。
public enum LocalBookConversion {
    public static let kindleExtensions: Set<String> = ["mobi", "azw3", "azw", "prc"]
    public static let markdownExtensions: Set<String> = ["md", "markdown"]
    public static var convertibleExtensions: Set<String> { kindleExtensions.union(markdownExtensions) }

    public static func isConvertible(_ url: URL) -> Bool {
        convertibleExtensions.contains(url.pathExtension.lowercased())
    }

    /// 文件开头（至少 68 字节）是不是 Mobipocket / KF8：偏移 60 处是「BOOKMOBI」。
    public static func isMOBI(header data: Data) -> Bool {
        MOBIFile.isMOBI(data)
    }

    /// 把 `source` 转成 EPUB 写到 `destination`（覆盖已有文件）。
    /// `fallbackTitle` 是文件里没有书名时用的书名（一般是原文件名去掉扩展名）。
    /// 失败时抛出带简体中文说明的错误（DRM、压缩方式不支持、文件损坏等），并删掉写了一半的文件。
    public static func convertToEPUB(source: URL, destination: URL, fallbackTitle: String) throws {
        do {
            if markdownExtensions.contains(source.pathExtension.lowercased()) {
                try MarkdownEPUBConverter.convert(source: source, to: destination, fallbackTitle: fallbackTitle)
            } else {
                try convertKindle(source: source, destination: destination, fallbackTitle: fallbackTitle)
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private static func convertKindle(source: URL, destination: URL, fallbackTitle: String) throws {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        let file = try MOBIFile(data: data)
        var book: MOBIConvertedBook
        switch file.kind {
        case .mobi6: book = try MOBI6Converter.convert(file)
        case .kf8: book = try KF8Converter.convert(file)
        }
        let title = book.metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if title.isEmpty {
            book.metadata.title = fallbackTitle
        }
        _ = try MOBIEPUBWriter.write(book, source: MOBIEPUBManifest.Source(original: data, kind: file.kind),
                                     identifier: "urn:sha256:" + EPUBPackageArchive.sha256(data), to: destination)
    }
}

// 拒收的 Kindle 文件在导入失败提示里怎么说（和其它导入错误一样显示）。
extension MOBIError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .encrypted: "这个 Kindle 文件有 DRM 版权保护，无法导入。请导入没有 DRM 的 MOBI / AZW3 文件"
        case .unknownCompression(let value):
            value == 17480
                ? "这个 Kindle 文件使用 HUFF/CDIC 压缩，暂不支持导入"
                : "这个 Kindle 文件的压缩方式暂不支持"
        case .notMOBI: "这不是 MOBI / AZW3 电子书文件，或文件已损坏"
        case .unsupportedEncoding: "这个 Kindle 文件的文字编码暂不支持"
        case .missingMOBIHeader, .truncatedRecord, .corruptText, .corruptIndex:
            "无法读取这个 Kindle 文件，文件可能已损坏"
        }
    }
}

extension MOBIEPUBWriter.WriteError: LocalizedError {
    var errorDescription: String? { "这个 Kindle 文件里没有可以阅读的正文" }
}

import CoreGraphics
#if canImport(CoreImage)
import CoreImage
#endif
import CoreText
import Foundation
import ImageIO
import SwiftSoup
import ZIPFoundation

/// 自研 EPUB 引擎（第 1 层）：解压 + 解析。
/// container.xml → OPF（元数据、manifest、spine 顺序）→ 目录（EPUB3 nav.xhtml / EPUB2 toc.ncx）→ 封面。
/// 资源按需从压缩包里读，不解压到磁盘；读文件加锁，后台排版和主线程取图可以同时进行。
public struct EPUBManifestItem: Sendable, Equatable {
    public let id: String
    public let path: String
    public let mediaType: String
    public let properties: [String]
}

public struct EPUBSpineItem: Sendable, Equatable {
    public let index: Int
    public let idref: String
    public let path: String
    public let linear: Bool
    /// 压缩前的字节数，用来不排版整本书就估算全书进度。
    public let byteSize: Int
    /// 这一页是固定版式（OPF 全书 rendition:layout = pre-paginated，或 itemref 上单独声明）。
    public var prePaginated = false
}

public struct EPUBTOCEntry: Sendable, Equatable {
    public let title: String
    public let path: String
    public let fragment: String?
    public let depth: Int
}

public struct EPUBPublicationMetadata: Sendable, Equatable {
    public var title = ""
    public var creators: [String] = []
    public var language = ""
    public var identifier = ""
    public var summary = ""
    /// spine 上声明 page-progression-direction="rtl"（多见于日文竖排书）。
    public var rightToLeft = false
    /// 全书固定版式：`<meta property="rendition:layout">pre-paginated</meta>`，
    /// 或旧式的 `<meta name="fixed-layout" content="true"/>`、iBooks display-options 的 fixed-layout。
    public var fixedLayout = false
    /// OPF 声明的页面大小（`rendition:viewport`，或 `<meta name="original-resolution" content="1072x1448"/>`）。
    public var viewport: CGSize?
    /// Kindle 式的 `<meta name="primary-writing-mode" content="vertical-rl"/>`。
    public var primaryWritingMode = ""
}

/// OPF 里固定版式、排版方向相关的声明（纯解析，单独拿出来便于测试）。
public enum EPUBRenditionParser {
    /// 全书的 rendition:layout（EPUB3 meta property，或旧式 meta name）：pre-paginated 返回 true。
    static func globalFixedLayout(metas: [(property: String?, name: String?, content: String?, text: String)]) -> Bool {
        for meta in metas {
            let property = (meta.property ?? "").lowercased()
            let name = (meta.name ?? "").lowercased()
            let value = (meta.content ?? meta.text).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if property == "rendition:layout" { return value == "pre-paginated" }
            // Kindle 的旧写法：<meta name="fixed-layout" content="true"/>。
            if name == "fixed-layout", value == "true" { return true }
        }
        return false
    }

    /// itemref 的 properties 覆盖全书设置：rendition:layout-pre-paginated / rendition:layout-reflowable。
    public static func isPrePaginated(global: Bool, itemProperties: [String]) -> Bool {
        let lowered = itemProperties.map { $0.lowercased() }
        if lowered.contains("rendition:layout-pre-paginated") { return true }
        if lowered.contains("rendition:layout-reflowable") { return false }
        return global
    }

    /// 「width=1072, height=1448」「1072x1448」这类写法里的宽高。
    public static func viewportSize(_ value: String) -> CGSize? {
        let lowered = value.lowercased()
        func number(after key: String) -> Double? {
            guard let range = lowered.range(of: key) else { return nil }
            var tail = lowered[range.upperBound...].drop { $0 == " " || $0 == "=" || $0 == ":" }
            tail = tail.prefix { $0.isNumber || $0 == "." }
            return Double(tail)
        }
        if let width = number(after: "width"), let height = number(after: "height"), width > 0, height > 0 {
            return CGSize(width: width, height: height)
        }
        let parts = lowered.split(whereSeparator: { $0 == "x" || $0 == "*" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2, let width = Double(parts[0]), let height = Double(parts[1]), width > 0, height > 0 {
            return CGSize(width: width, height: height)
        }
        return nil
    }

    nonisolated(unsafe) private static let viewportMeta = try? NSRegularExpression(
        pattern: #"<meta\b[^>]*\bname\s*=\s*["']viewport["'][^>]*>"#, options: [.caseInsensitive]
    )
    nonisolated(unsafe) private static let contentAttribute = try? NSRegularExpression(
        pattern: #"\bcontent\s*=\s*["']([^"']*)["']"#, options: [.caseInsensitive]
    )
    nonisolated(unsafe) private static let svgViewBox = try? NSRegularExpression(
        pattern: #"<svg\b[^>]*\bviewBox\s*=\s*["']\s*-?[\d.]+[\s,]+-?[\d.]+[\s,]+([\d.]+)[\s,]+([\d.]+)\s*["']"#,
        options: [.caseInsensitive]
    )

    /// 固定版式页面的大小：viewport meta，没有时用 SVG 的 viewBox。
    public static func pageSize(html: String) -> CGSize? {
        let ns = html as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let viewportMeta = Self.viewportMeta, let contentAttribute = Self.contentAttribute,
           let tag = viewportMeta.firstMatch(in: html, range: full) {
            let text = ns.substring(with: tag.range)
            let textNS = text as NSString
            if let content = contentAttribute.firstMatch(in: text, range: NSRange(location: 0, length: textNS.length)),
               let size = viewportSize(textNS.substring(with: content.range(at: 1))) {
                return size
            }
        }
        if let svgViewBox = Self.svgViewBox, let match = svgViewBox.firstMatch(in: html, range: full),
           let width = Double(ns.substring(with: match.range(at: 1))),
           let height = Double(ns.substring(with: match.range(at: 2))), width > 0, height > 0 {
            return CGSize(width: width, height: height)
        }
        return nil
    }

    nonisolated(unsafe) private static let headTag = try? NSRegularExpression(pattern: #"<head\b[^>]*>"#, options: [.caseInsensitive])
    nonisolated(unsafe) private static let htmlTag = try? NSRegularExpression(pattern: #"<html\b[^>]*>"#, options: [.caseInsensitive])

    /// 固定版式页面按屏幕缩放：去掉书里的 viewport，换成「页面宽高 + 固定缩放比例」的 viewport，
    /// 网页按原来的大小排版、整页缩小（或放大）到 `fit` 大小，不重新排版。
    public static func fittingViewport(html: String, page: CGSize, fit: CGSize) -> String {
        guard page.width > 0, page.height > 0, fit.width > 0, fit.height > 0 else { return html }
        let scale = min(fit.width / page.width, fit.height / page.height)
        let number: (Double) -> String = { String(format: "%.4f", $0) }
        let meta = "<meta name=\"viewport\" content=\"width=\(Int(page.width.rounded())), height=\(Int(page.height.rounded())), "
            + "initial-scale=\(number(Double(scale))), minimum-scale=\(number(Double(scale))), "
            + "maximum-scale=\(number(Double(scale))), user-scalable=no\"/>"
        var result = html
        if let viewportMeta = Self.viewportMeta {
            result = viewportMeta.stringByReplacingMatches(in: result, range: NSRange(location: 0, length: (result as NSString).length),
                                                          withTemplate: "")
        }
        let ns = result as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let headTag = Self.headTag, let head = headTag.firstMatch(in: result, range: full) {
            return ns.replacingCharacters(in: NSRange(location: NSMaxRange(head.range), length: 0), with: meta)
        }
        if let htmlTag = Self.htmlTag, let root = htmlTag.firstMatch(in: result, range: full) {
            return ns.replacingCharacters(in: NSRange(location: NSMaxRange(root.range), length: 0), with: "<head>\(meta)</head>")
        }
        return meta + result
    }

    nonisolated(unsafe) private static let writingModeRule = try? NSRegularExpression(
        pattern: #"([^{}]*)\{([^{}]*(?:-epub-|-webkit-)?writing-mode\s*:\s*(?:vertical-rl|tb-rl)[^{}]*)\}"#,
        options: [.caseInsensitive]
    )
    nonisolated(unsafe) private static let rootTag = try? NSRegularExpression(
        pattern: #"<(?:html|body)\b[^>]*>"#, options: [.caseInsensitive]
    )
    nonisolated(unsafe) private static let classAttribute = try? NSRegularExpression(
        pattern: #"\bclass\s*=\s*["']([^"']*)["']"#, options: [.caseInsensitive]
    )
    nonisolated(unsafe) private static let verticalDeclaration = try? NSRegularExpression(
        pattern: #"writing-mode\s*:\s*(?:vertical-rl|tb-rl)"#, options: [.caseInsensitive]
    )

    /// 书是否声明整体竖排：OPF primary-writing-mode 为 vertical-rl；或样式表里 html / body / :root
    /// （或正文 html、body 标签上用到的 class）的规则写了 writing-mode: vertical-rl（含 -epub- / -webkit- 前缀）；
    /// 或正文 html、body 标签的 style 属性里直接写了。只在某些段落、某个 class 上竖排（书里没用到根上）不算。
    public static func declaresVerticalWriting(primaryWritingMode: String, styleSheets: [String], documents: [String]) -> Bool {
        if primaryWritingMode.lowercased().hasPrefix("vertical") { return true }
        guard let writingModeRule = Self.writingModeRule, let rootTag = Self.rootTag, let classAttribute = Self.classAttribute,
              let verticalDeclaration = Self.verticalDeclaration else { return false }
        var rootClasses: Set<String> = []
        for document in documents {
            let ns = document as NSString
            for match in rootTag.matches(in: document, range: NSRange(location: 0, length: ns.length)) {
                let tag = ns.substring(with: match.range)
                let tagRange = NSRange(location: 0, length: (tag as NSString).length)
                if tag.lowercased().contains("style"),
                   verticalDeclaration.firstMatch(in: tag, range: tagRange) != nil { return true }
                if let classMatch = classAttribute.firstMatch(in: tag, range: tagRange) {
                    let names = (tag as NSString).substring(with: classMatch.range(at: 1)).split(whereSeparator: \.isWhitespace)
                    rootClasses.formUnion(names.map { $0.lowercased() })
                }
            }
        }
        for sheet in styleSheets {
            let ns = sheet as NSString
            for match in writingModeRule.matches(in: sheet, range: NSRange(location: 0, length: ns.length)) {
                let selectors = ns.substring(with: match.range(at: 1)).lowercased()
                for selector in selectors.split(separator: ",") {
                    let last = selector.split(whereSeparator: { $0.isWhitespace || $0 == ">" || $0 == "+" || $0 == "~" }).last.map(String.init) ?? ""
                    let simple = last.trimmingCharacters(in: .whitespacesAndNewlines)
                    if simple == "html" || simple == "body" || simple == ":root" { return true }
                    let pieces = simple.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
                    let tagName = pieces.first ?? ""
                    let classes = Array(pieces.dropFirst())
                    if !classes.isEmpty, ["", "html", "body"].contains(tagName), classes.allSatisfy({ rootClasses.contains($0) }) {
                        return true
                    }
                }
            }
        }
        return false
    }
}

/// 书里声明的排版方向（首次打开时作阅读设置的默认值）。
public struct EPUBDeclaredDirection: Sendable, Equatable {
    public var vertical: Bool
    public var rightToLeft: Bool

    public init(vertical: Bool, rightToLeft: Bool) {
        self.vertical = vertical
        self.rightToLeft = rightToLeft
    }
}

public final class EPUBPublication: @unchecked Sendable {
    public let url: URL
    public let packagePath: String
    public let metadata: EPUBPublicationMetadata
    public let manifest: [EPUBManifestItem]
    public let spine: [EPUBSpineItem]
    public let toc: [EPUBTOCEntry]
    public let coverImagePath: String?

    private let archive: Archive
    private let entries: [String: Entry]
    private let encryptedPaths: Set<String>
    private let lock = NSLock()
    private let imageCache = NSCache<NSString, CGImage>()
    private var imageSizes: [String: CGSize] = [:]
    private var styleSheets: [String: EPUBStyleSheet] = [:]
    private var fontDescriptors: [String: FontBox] = [:]
    static let resourceLimit = 48 * 1_024 * 1_024

    public convenience init(url: URL) throws {
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) } catch { throw EPUBError.invalidArchive }
        try self.init(url: url, archive: archive)
    }

    init(url: URL, archive: Archive) throws {
        self.url = url
        self.archive = archive
        var entries: [String: Entry] = [:]
        for entry in archive {
            guard entries.count < 50_000 else { throw EPUBError.resourceTooLarge }
            guard entry.type == .file else { continue }
            guard Self.safePath(entry.path) else { continue }
            if entries[entry.path] == nil { entries[entry.path] = entry }
        }
        self.entries = entries

        let containerData = try Self.read("META-INF/container.xml", archive: archive, entries: entries)
        let container = try EPUBEngineXML.parse(containerData)
        guard let fullPath = container.descendants("rootfile").compactMap({ $0.attributes["full-path"] }).first,
              let opfPath = Self.resolve(fullPath, relativeTo: "")?.path else { throw EPUBError.invalidPackage }
        packagePath = opfPath
        let package = try EPUBEngineXML.parse(Self.read(opfPath, archive: archive, entries: entries))
        guard let manifestNode = package.child("manifest"), let spineNode = package.child("spine") else {
            throw EPUBError.invalidPackage
        }

        // 元数据
        var meta = EPUBPublicationMetadata()
        let metadataNode = package.child("metadata")
        func first(_ name: String) -> String {
            metadataNode?.descendants(name).first?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        meta.title = first("title")
        meta.creators = metadataNode?.descendants("creator").map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
        meta.language = first("language")
        meta.identifier = first("identifier")
        meta.summary = first("description")
        meta.rightToLeft = spineNode.attributes["page-progression-direction"]?.lowercased() == "rtl"
        let metaNodes = metadataNode?.descendants("meta") ?? []
        let metas = metaNodes.map { node in
            (property: node.attributes["property"], name: node.attributes["name"], content: node.attributes["content"], text: node.text)
        }
        meta.fixedLayout = EPUBRenditionParser.globalFixedLayout(metas: metas)
        if !meta.fixedLayout, entries["META-INF/com.apple.ibooks.display-options.xml"] != nil,
           let data = try? Self.read("META-INF/com.apple.ibooks.display-options.xml", archive: archive, entries: entries),
           let options = try? EPUBEngineXML.parse(data) {
            meta.fixedLayout = options.descendants("option").contains {
                $0.attributes["name"] == "fixed-layout" && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
            }
        }
        for item in metas {
            let key = (item.property ?? item.name ?? "").lowercased()
            let value = (item.content ?? item.text).trimmingCharacters(in: .whitespacesAndNewlines)
            if key == "rendition:viewport" || key == "original-resolution", meta.viewport == nil {
                meta.viewport = EPUBRenditionParser.viewportSize(value)
            }
            if key == "primary-writing-mode" { meta.primaryWritingMode = value }
        }
        metadata = meta

        // manifest
        var items: [EPUBManifestItem] = []
        for node in manifestNode.children where node.name == "item" {
            guard let id = node.attributes["id"], let href = node.attributes["href"],
                  let ref = Self.resolve(href, relativeTo: opfPath) else { continue }
            items.append(EPUBManifestItem(
                id: id, path: ref.path, mediaType: (node.attributes["media-type"] ?? "").lowercased(),
                properties: (node.attributes["properties"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
            ))
        }
        manifest = items
        var byID: [String: EPUBManifestItem] = [:]
        for item in items where byID[item.id] == nil { byID[item.id] = item }

        // spine：按 OPF 顺序；非 XHTML 的条目（偶见 SVG / 图片）和缺文件的条目跳过。
        var spineItems: [EPUBSpineItem] = []
        for node in spineNode.children where node.name == "itemref" {
            guard let idref = node.attributes["idref"], let item = byID[idref] else { continue }
            let isDocument = item.mediaType.contains("html") || item.path.lowercased().hasSuffix(".xhtml")
                || item.path.lowercased().hasSuffix(".html") || item.path.lowercased().hasSuffix(".htm")
            guard isDocument, let entry = entries[item.path] else { continue }
            var spineItem = EPUBSpineItem(
                index: spineItems.count, idref: idref, path: item.path,
                linear: node.attributes["linear"]?.lowercased() != "no",
                byteSize: max(Int(entry.uncompressedSize), 1)
            )
            let itemProperties = (node.attributes["properties"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
            spineItem.prePaginated = EPUBRenditionParser.isPrePaginated(global: meta.fixedLayout, itemProperties: itemProperties)
            spineItems.append(spineItem)
        }
        guard !spineItems.isEmpty else { throw EPUBError.invalidPackage }
        spine = spineItems

        var encrypted: Set<String> = []
        if entries["META-INF/encryption.xml"] != nil,
           let data = try? Self.read("META-INF/encryption.xml", archive: archive, entries: entries),
           let encryption = try? EPUBEngineXML.parse(data) {
            encrypted = Set(encryption.descendants("CipherReference").compactMap {
                $0.attributes["URI"].flatMap { Self.resolve($0, relativeTo: "")?.path }
            })
        }
        encryptedPaths = encrypted
        guard !spineItems.contains(where: { encrypted.contains($0.path) }) else { throw EPUBError.encrypted }

        // 封面：cover-image 属性 → <meta name="cover"> → guide。
        var cover = items.first { $0.properties.contains("cover-image") && $0.mediaType.hasPrefix("image/") }?.path
        if cover == nil, let coverID = metadataNode?.descendants("meta").first(where: { $0.attributes["name"] == "cover" })?.attributes["content"],
           let item = byID[coverID], item.mediaType.hasPrefix("image/") {
            cover = item.path
        }
        if cover == nil {
            cover = package.descendants("reference").first { ref in
                (ref.attributes["type"] ?? "").lowercased().contains("cover")
                    && (ref.attributes["href"].map { Self.isImagePath($0) } ?? false)
            }?.attributes["href"].flatMap { Self.resolve($0, relativeTo: opfPath)?.path }
        }
        coverImagePath = cover.flatMap { entries[$0] != nil ? $0 : nil }

        // 目录
        toc = Self.parseTOC(items: items, spineNode: spineNode, archive: archive, entries: entries)
        imageCache.countLimit = 24
    }

    // MARK: - 资源

    public func data(at path: String) throws -> Data {
        guard !encryptedPaths.contains(path) else { throw EPUBError.encrypted }
        lock.lock()
        defer { lock.unlock() }
        return try Self.read(path, archive: archive, entries: entries)
    }

    public func contains(_ path: String) -> Bool { entries[path] != nil }

    /// 整本书按固定版式显示：全书声明 pre-paginated，或每个 spine 页都单独声明了 pre-paginated。
    /// 流式书里只有封面等个别页是固定版式时仍按流式排版（封面本来就整页显示图片）。
    public var isFixedLayout: Bool {
        metadata.fixedLayout || (!spine.isEmpty && spine.allSatisfy(\.prePaginated))
    }

    /// 一个固定版式页面的大小：XHTML 的 `<meta name="viewport" content="width=…, height=…">`，
    /// 没有时用 SVG 的 viewBox / 宽高，再没有用 OPF 的 rendition:viewport；都没有返回 nil（按屏幕大小显示）。
    public func fixedPageSize(spine index: Int) -> CGSize? {
        guard spine.indices.contains(index), let html = try? text(at: spine[index].path) else { return metadata.viewport }
        return EPUBRenditionParser.pageSize(html: html) ?? metadata.viewport
    }

    /// 书里声明的排版方向：spine 的 page-progression-direction、OPF primary-writing-mode、
    /// 样式表或正文根元素上的 writing-mode: vertical-rl（竖排的书翻页方向也是从右往左）。
    public func declaredDirection() -> EPUBDeclaredDirection {
        var sheets: [String] = []
        var total = 0
        for item in manifest where item.mediaType == "text/css" || item.path.lowercased().hasSuffix(".css") {
            guard total < 4 * 1_024 * 1_024, let sheet = try? text(at: item.path) else { continue }
            total += sheet.utf8.count
            sheets.append(sheet)
            if sheets.count >= 40 { break }
        }
        // 正文里的 html / body 标签（只看开头几页、每页开头一段，class 和 style 属性都在那里）。
        var documents: [String] = []
        for item in spine.prefix(6) {
            guard let html = try? text(at: item.path) else { continue }
            documents.append(String(html.prefix(8_000)))
        }
        let vertical = EPUBRenditionParser.declaresVerticalWriting(
            primaryWritingMode: metadata.primaryWritingMode, styleSheets: sheets, documents: documents
        )
        return EPUBDeclaredDirection(vertical: vertical, rightToLeft: metadata.rightToLeft || vertical)
    }

    public func spineIndex(forPath path: String) -> Int? {
        spine.firstIndex { $0.path == path }
    }

    public func manifestItem(path: String) -> EPUBManifestItem? {
        manifest.first { $0.path == path }
    }

    /// 文档文字（自动识别 UTF-8 / UTF-16 / GBK）。
    public func text(at path: String) throws -> String {
        let data = try self.data(at: path)
        if data.starts(with: [0xEF, 0xBB, 0xBF]), let value = String(data: data.dropFirst(3), encoding: .utf8) { return value }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let value = String(data: data, encoding: .utf16) {
            return value
        }
        if let value = String(data: data, encoding: .utf8) { return value }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let value = String(data: data, encoding: String.Encoding(rawValue: gb)) { return value }
        return String(decoding: data, as: UTF8.self)
    }

    /// 图片像素尺寸（只读文件头，不解码）。
    public func imageSize(at path: String) -> CGSize? {
        lock.lock()
        if let size = imageSizes[path] { lock.unlock(); return size }
        lock.unlock()
        guard let data = try? self.data(at: path),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var size: CGSize?
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
           let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, width > 0, height > 0 {
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            size = orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        } else if Self.isSVG(path), let text = try? self.text(at: path) {
            size = Self.svgSize(text)
        }
        lock.lock()
        imageSizes[path] = size ?? .zero
        lock.unlock()
        return size
    }

    /// 正文里的一张图：图片文件，或者直接写在正文里的 <svg>（画成位图后缓存）。
    public func image(for run: EPUBImageRun, maxPixel: Int = 2_048) -> CGImage? {
        guard let source = run.svgSource else { return image(at: run.path, maxPixel: maxPixel) }
        let key = "\(run.path)|\(maxPixel)" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        guard let image = EPUBSVGRenderer.render(source, maxPixel: maxPixel) else { return nil }
        imageCache.setObject(image, forKey: key)
        return image
    }

    /// 解码后的图片（按最长边像素下采样并缓存），绘制页面时用。SVG 文件由 EPUBSVGRenderer 画成位图。
    public func image(at path: String, maxPixel: Int = 2_048) -> CGImage? {
        let key = "\(path)|\(maxPixel)" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        if Self.isSVG(path) {
            guard let text = try? self.text(at: path), let image = EPUBSVGRenderer.render(text, maxPixel: maxPixel) else { return nil }
            imageCache.setObject(image, forKey: key)
            return image
        }
        guard let data = try? self.data(at: path),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        imageCache.setObject(image, forKey: key)
        return image
    }

    func styleSheet(at path: String) -> EPUBStyleSheet {
        styleSheet(at: path, depth: 0)
    }

    /// 读样式表：@import 的样式表排在前面（层叠顺序和浏览器一致），@font-face 的字体地址换算成书内路径。
    private func styleSheet(at path: String, depth: Int) -> EPUBStyleSheet {
        lock.lock()
        if let sheet = styleSheets[path] { lock.unlock(); return sheet }
        lock.unlock()
        let parsed = (try? text(at: path)).map { EPUBStyleSheet.parse($0) } ?? EPUBStyleSheet()
        var sheet = EPUBStyleSheet()
        if depth < 4 {
            for href in parsed.imports {
                guard let ref = Self.resolve(href, relativeTo: path), ref.path != path else { continue }
                sheet.append(styleSheet(at: ref.path, depth: depth + 1))
            }
        }
        var own = parsed
        own.fontFaces = parsed.fontFaces.map { face in
            var resolved = face
            resolved.sources = face.sources.compactMap { Self.resolve($0, relativeTo: path)?.path }
            return resolved
        }
        sheet.append(own)
        lock.lock()
        styleSheets[path] = sheet
        lock.unlock()
        return sheet
    }

    /// 书里自带的字体文件（@font-face）→ CoreText 字体描述（只在本进程内使用，不注册到系统）。
    public func fontDescriptor(at path: String) -> CTFontDescriptor? {
        lock.lock()
        if let cached = fontDescriptors[path] { lock.unlock(); return cached.descriptor }
        lock.unlock()
        var descriptor: CTFontDescriptor?
        if contains(path), let data = try? self.data(at: path), data.count < 32 * 1_024 * 1_024 {
            descriptor = CTFontManagerCreateFontDescriptorFromData(data as CFData)
        }
        lock.lock()
        fontDescriptors[path] = FontBox(descriptor: descriptor)
        lock.unlock()
        return descriptor
    }

    private final class FontBox {
        let descriptor: CTFontDescriptor?
        init(descriptor: CTFontDescriptor?) { self.descriptor = descriptor }
    }

    /// 全书进度（0～1）：按 spine 各文件字节数估算，不需要排版整本书。
    public func progress(spineIndex: Int, fraction: Double) -> Double {
        guard spine.indices.contains(spineIndex) else { return 0 }
        let total = spine.reduce(0) { $0 + $1.byteSize }
        let before = spine[..<spineIndex].reduce(0) { $0 + $1.byteSize }
        let value = (Double(before) + Double(spine[spineIndex].byteSize) * min(max(fraction, 0), 1)) / Double(max(total, 1))
        return min(max(value, 0), 1)
    }

    // MARK: - 目录

    private static func parseTOC(items: [EPUBManifestItem], spineNode: EPUBEngineXML,
                                 archive: Archive, entries: [String: Entry]) -> [EPUBTOCEntry] {
        if let nav = items.first(where: { $0.properties.contains("nav") }),
           let data = try? read(nav.path, archive: archive, entries: entries) {
            let html = String(decoding: data, as: UTF8.self)
            if let doc = try? SwiftSoup.parse(html), let navs = try? doc.select("nav").array() {
                let tocNav = navs.first { node in
                    let type = ((try? node.attr("epub:type")) ?? "").lowercased()
                    return type.split(whereSeparator: \.isWhitespace).contains("toc") || (try? node.attr("role")) == "doc-toc"
                } ?? navs.first
                var result: [EPUBTOCEntry] = []
                func walk(_ list: Element, depth: Int) {
                    for li in list.children().array() where li.tagName().lowercased() == "li" {
                        if let link = li.children().array().first(where: { ["a", "span"].contains($0.tagName().lowercased()) }) {
                            let title = ((try? link.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            if let href = try? link.attr("href"), !href.isEmpty, let ref = resolve(href, relativeTo: nav.path) {
                                result.append(EPUBTOCEntry(title: title, path: ref.path, fragment: ref.fragment, depth: depth))
                            }
                        }
                        for sub in li.children().array() where ["ol", "ul"].contains(sub.tagName().lowercased()) {
                            walk(sub, depth: depth + 1)
                        }
                    }
                }
                if let tocNav {
                    for list in tocNav.children().array() where ["ol", "ul"].contains(list.tagName().lowercased()) {
                        walk(list, depth: 0)
                    }
                }
                if !result.isEmpty { return result }
            }
        }
        let tocID = spineNode.attributes["toc"]
        guard let ncx = items.first(where: { $0.id == tocID }) ?? items.first(where: { $0.mediaType == "application/x-dtbncx+xml" }),
              let data = try? read(ncx.path, archive: archive, entries: entries),
              let root = try? EPUBEngineXML.parse(data) else { return [] }
        var result: [EPUBTOCEntry] = []
        func walk(_ node: EPUBEngineXML, depth: Int) {
            for point in node.children where point.name == "navPoint" {
                let title = point.child("navLabel")?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if let src = point.child("content")?.attributes["src"], let ref = resolve(src, relativeTo: ncx.path) {
                    result.append(EPUBTOCEntry(title: title, path: ref.path, fragment: ref.fragment, depth: depth))
                }
                walk(point, depth: depth + 1)
            }
        }
        if let map = root.descendants("navMap").first { walk(map, depth: 0) }
        return result
    }

    // MARK: - 工具

    static func read(_ path: String, archive: Archive, entries: [String: Entry]) throws -> Data {
        guard let entry = entries[path] else { throw EPUBError.missingResource(path) }
        guard entry.uncompressedSize <= resourceLimit else { throw EPUBError.resourceTooLarge }
        var result = Data()
        result.reserveCapacity(Int(entry.uncompressedSize))
        _ = try archive.extract(entry, skipCRC32: true) { chunk in
            guard result.count + chunk.count <= resourceLimit else { throw EPUBError.resourceTooLarge }
            result.append(chunk)
        }
        return result
    }

    static func safePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0")
            && !path.split(separator: "/").contains("..")
    }

    static func isImagePath(_ href: String) -> Bool {
        let lower = href.lowercased().split(separator: "#").first.map(String.init) ?? ""
        return [".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".svg", ".heic"].contains { lower.hasSuffix($0) }
    }

    static func isSVG(_ path: String) -> Bool { path.lowercased().hasSuffix(".svg") }

    static func svgSize(_ text: String) -> CGSize? {
        EPUBSVGRenderer.intrinsicSize(text)
    }

    /// 相对路径换算成压缩包里的路径；外部链接（http、mailto…）返回 nil。
    public static func resolve(_ href: String, relativeTo base: String) -> (path: String, fragment: String?)? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("\\"), URLComponents(string: trimmed)?.scheme == nil else { return nil }
        let parts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0])
        let pathPart = rawPath.removingPercentEncoding ?? rawPath
        var components: [String]
        if pathPart.isEmpty {
            components = base.split(separator: "/").map(String.init)
        } else if pathPart.hasPrefix("/") {
            components = []
        } else {
            components = base.split(separator: "/").dropLast().map(String.init)
        }
        if !pathPart.isEmpty {
            for part in pathPart.split(separator: "/") {
                if part == "." || part.isEmpty { continue }
                if part == ".." {
                    guard !components.isEmpty else { return nil }
                    components.removeLast()
                } else {
                    components.append(String(part))
                }
            }
        }
        let path = components.joined(separator: "/")
        guard safePath(path) else { return nil }
        let fragment = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : nil
        return (path, fragment?.isEmpty == false ? fragment : nil)
    }
}

/// 命名空间无关的小型 XML 树（container.xml、OPF、NCX）。
final class EPUBEngineXML: NSObject, XMLParserDelegate {
    var name = ""
    var attributes: [String: String] = [:]
    var children: [EPUBEngineXML] = []
    var text = ""
    private var stack: [EPUBEngineXML] = []
    private var count = 0

    func child(_ name: String) -> EPUBEngineXML? { children.first { $0.name == name } }

    func descendants(_ name: String) -> [EPUBEngineXML] {
        var result: [EPUBEngineXML] = []
        for child in children {
            if child.name == name { result.append(child) }
            result.append(contentsOf: child.descendants(name))
        }
        return result
    }

    static func parse(_ data: Data) throws -> EPUBEngineXML {
        let delegate = EPUBEngineXML()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        _ = parser.parse()
        guard let root = delegate.children.first else { throw EPUBError.invalidPackage }
        return root
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        count += 1
        guard stack.count < 128, count <= 100_000 else { parser.abortParsing(); return }
        let node = EPUBEngineXML()
        node.name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        var attrs = attributeDict
        // 带前缀的属性（opf:role、xlink:href）同时按去掉前缀的名字存一份。
        for (key, value) in attributeDict where key.contains(":") {
            let short = String(key.split(separator: ":").last ?? "")
            if attrs[short] == nil { attrs[short] = value }
        }
        node.attributes = attrs
        (stack.last ?? self).children.append(node)
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        for node in stack where node.text.utf8.count < 1_000_000 { node.text += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        self.parser(parser, foundCharacters: String(decoding: CDATABlock, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }
}


// MARK: - SVG

/// 自研 SVG 绘制（CoreGraphics）：path、rect、circle、ellipse、line、polyline、polygon、g，
/// 填充 / 描边 / 透明度 / transform / viewBox（xMidYMid meet）；线性 / 径向渐变（stop、gradientUnits、gradientTransform、
/// href 继承）、<text> / <tspan>（字号、字体、粗细、text-anchor、dx / dy）、<use> / <defs> / <symbol>、
/// 简单的 clip-path、<style> 里的类选择器，以及常用滤镜：高斯模糊（feGaussianBlur）和投影（feDropShadow，
/// 或 feOffset + feGaussianBlur + feMerge 写法）。不支持图案填充、蒙版、其它滤镜、文字路径、内嵌位图，这些部分不画。
/// 用于书里直接写在正文里的花饰、分隔线、简单插图，以及 .svg 图片文件（ImageIO 不能解码 SVG）。
public enum EPUBSVGRenderer {
    struct Paint {
        var fill: CGColor? = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [0, 0, 0, 1])
        var stroke: CGColor?
        var strokeWidth: CGFloat = 1
        var opacity: CGFloat = 1
        var fillOpacity: CGFloat = 1
        var strokeOpacity: CGFloat = 1
        var evenOdd = false
        /// fill / stroke 引用的渐变（id）。
        var fillRef: String?
        var strokeRef: String?
        var fontSize: CGFloat = 16
        var fontFamily: String?
        var fontBold = false
        var fontItalic = false
        /// start / middle / end
        var textAnchor = "start"
    }

    /// 一次绘制的上下文：id → 元素（渐变、<use>、<symbol>、滤镜、裁剪），<style> 里的规则，视口和位图大小。
    final class Document {
        var ids: [String: Element] = [:]
        var classRules: [String: [String: String]] = [:]
        var tagRules: [String: [String: String]] = [:]
        var idRules: [String: [String: String]] = [:]
        let viewport: CGSize
        let pixelSize: CGSize

        init(root: Element, viewport: CGSize, pixelSize: CGSize) {
            self.viewport = viewport
            self.pixelSize = pixelSize
            for element in ((try? root.select("[id]").array()) ?? []) {
                let id = element.id()
                if !id.isEmpty, ids[id] == nil { ids[id] = element }
            }
            for style in ((try? root.select("style").array()) ?? []) {
                parseStyle(style.data().isEmpty ? ((try? style.text()) ?? "") : style.data())
            }
        }

        private func parseStyle(_ css: String) {
            guard let expression = try? NSRegularExpression(pattern: #"([^{}]+)\{([^}]*)\}"#) else { return }
            let text = css as NSString
            for match in expression.matches(in: css, range: NSRange(location: 0, length: text.length)) {
                let selectors = text.substring(with: match.range(at: 1))
                var declarations: [String: String] = [:]
                for item in text.substring(with: match.range(at: 2)).split(separator: ";") {
                    let parts = item.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if parts.count == 2 { declarations[parts[0].lowercased()] = parts[1] }
                }
                for selector in selectors.split(separator: ",") {
                    let name = selector.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, !name.contains(" "), !name.contains(">") else { continue }
                    if name.hasPrefix(".") {
                        classRules[String(name.dropFirst()), default: [:]].merge(declarations) { $1 }
                    } else if name.hasPrefix("#") {
                        idRules[String(name.dropFirst()), default: [:]].merge(declarations) { $1 }
                    } else {
                        tagRules[name.lowercased(), default: [:]].merge(declarations) { $1 }
                    }
                }
            }
        }

        /// url(#id) / #id → 元素。
        func element(_ reference: String?) -> Element? {
            guard let id = EPUBSVGRenderer.referenceID(reference) else { return nil }
            return ids[id]
        }

        /// 元素的属性：表现属性 < <style> 里的规则（标签、类、id）< style="…"。
        func attributes(_ element: Element) -> [String: String] {
            var result = EPUBSVGRenderer.lowercasedAttributes(element, includesStyle: false)
            let inline = result["style"]
            if let rules = tagRules[EPUBSVGRenderer.localTag(element)] { result.merge(rules) { $1 } }
            for name in (result["class"] ?? "").split(separator: " ") {
                if let rules = classRules[String(name)] { result.merge(rules) { $1 } }
            }
            if let rules = idRules[element.id()] { result.merge(rules) { $1 } }
            if let inline { result.merge(EPUBSVGRenderer.styleDeclarations(inline)) { $1 } }
            return result
        }
    }

    /// width / height（px、pt，不含百分比），没有时用 viewBox 的宽高。
    public static func intrinsicSize(_ source: String) -> CGSize? {
        guard let root = rootElement(source) else { return nil }
        let attributes = lowercasedAttributes(root)
        let box = viewBox(attributes["viewbox"])
        let width = length(attributes["width"])
        let height = length(attributes["height"])
        if let width, let height, width > 0, height > 0 { return CGSize(width: width, height: height) }
        if let box, box.width > 0, box.height > 0 {
            if let width, width > 0 { return CGSize(width: width, height: width * box.height / box.width) }
            if let height, height > 0 { return CGSize(width: height * box.width / box.height, height: height) }
            return box.size
        }
        return nil
    }

    public static func render(_ source: String, maxPixel: Int) -> CGImage? {
        guard let root = rootElement(source) else { return nil }
        let attributes = lowercasedAttributes(root)
        let size = intrinsicSize(source) ?? CGSize(width: 300, height: 150)
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(CGFloat(max(maxPixel, 16)) / max(size.width, size.height), 6)
        let pixelWidth = max(Int((size.width * scale).rounded()), 1)
        let pixelHeight = max(Int((size.height * scale).rounded()), 1)
        guard pixelWidth * pixelHeight <= 4096 * 4096,
              let context = makeContext(width: pixelWidth, height: pixelHeight) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        // SVG 坐标 y 向下：翻转。
        context.translateBy(x: 0, y: CGFloat(pixelHeight))
        context.scaleBy(x: scale, y: -scale)
        let box = viewBox(attributes["viewbox"])
        if let box, box.width > 0, box.height > 0 {
            let factor = min(size.width / box.width, size.height / box.height)
            context.translateBy(x: (size.width - box.width * factor) / 2, y: (size.height - box.height * factor) / 2)
            context.scaleBy(x: factor, y: factor)
            context.translateBy(x: -box.minX, y: -box.minY)
        }
        context.setLineJoin(.round)
        let document = Document(root: root, viewport: box?.size ?? size,
                                pixelSize: CGSize(width: pixelWidth, height: pixelHeight))
        var paint = Paint()
        apply(document.attributes(root), to: &paint)
        var count = 0
        draw(children: root, paint: paint, context: context, document: document, depth: 0, count: &count)
        return context.makeImage()
    }

    static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    // MARK: 解析

    static func rootElement(_ source: String) -> Element? {
        guard let document = try? SwiftSoup.parse(source, "", Parser.xmlParser()) else { return nil }
        return ((try? document.getElementsByTag("svg").first()) ?? nil)
            ?? document.children().array().first { $0.tagName().lowercased().hasSuffix("svg") }
    }

    static func localTag(_ element: Element) -> String {
        var tag = element.tagName().lowercased()
        if let colon = tag.lastIndex(of: ":") { tag = String(tag[tag.index(after: colon)...]) }
        return tag
    }

    /// url(#id)、url('#id')、#id → id。
    static func referenceID(_ value: String?) -> String? {
        guard var text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.lowercased().hasPrefix("url(") {
            text = String(text.dropFirst(4))
            if let close = text.firstIndex(of: ")") { text = String(text[..<close]) }
            text = text.trimmingCharacters(in: CharacterSet(charactersIn: "'\" "))
        }
        guard let hash = text.firstIndex(of: "#") else { return nil }
        let id = String(text[text.index(after: hash)...]).trimmingCharacters(in: .whitespaces)
        return id.isEmpty ? nil : id
    }

    static func styleDeclarations(_ style: String) -> [String: String] {
        var result: [String: String] = [:]
        for item in style.split(separator: ";") {
            let parts = item.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count == 2 { result[parts[0].lowercased()] = parts[1] }
        }
        return result
    }

    static func lowercasedAttributes(_ element: Element, includesStyle: Bool = true) -> [String: String] {
        var result: [String: String] = [:]
        if let attributes = element.getAttributes() {
            for attribute in attributes.asList() {
                var key = attribute.getKey().lowercased()
                if let colon = key.lastIndex(of: ":"), key.hasPrefix("svg:") { key = String(key[key.index(after: colon)...]) }
                result[key] = attribute.getValue()
            }
        }
        // style="fill:red;stroke:#000"
        if includesStyle, let style = result["style"] {
            result.merge(styleDeclarations(style)) { $1 }
        }
        return result
    }

    static func length(_ value: String?) -> CGFloat? {
        guard var text = value?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty, !text.hasSuffix("%") else { return nil }
        var factor: CGFloat = 1
        for (unit, multiplier) in [("px", 1.0), ("pt", 1.333), ("rem", 16.0), ("em", 16.0), ("mm", 3.78), ("cm", 37.8), ("in", 96.0)] where text.hasSuffix(unit) {
            text.removeLast(unit.count)
            factor = CGFloat(multiplier)
            break
        }
        return Double(text).map { CGFloat($0) * factor }
    }

    static func viewBox(_ value: String?) -> CGRect? {
        guard let value else { return nil }
        let values = numbers(in: value)
        guard values.count == 4 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    static func numbers(in text: String) -> [CGFloat] {
        var scanner = PathScanner(text)
        var result: [CGFloat] = []
        while let number = scanner.number() { result.append(number) }
        return result
    }

    static func color(_ value: String?, current: CGColor?) -> CGColor?? {
        guard let raw = value?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return nil }
        if raw == "none" || raw == "transparent" { return .some(nil) }
        if raw.hasPrefix("url(") {
            // url(#渐变) 后面可以跟一个备用颜色。
            if let close = raw.firstIndex(of: ")"), case .some(.some(let fallback)) = color(String(raw[raw.index(after: close)...]), current: nil) {
                return .some(fallback)
            }
            return .some(current ?? CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [0.5, 0.5, 0.5, 1]))
        }
        if raw == "currentcolor" || raw == "inherit" { return nil }
        let named: [String: (CGFloat, CGFloat, CGFloat)] = [
            "black": (0, 0, 0), "white": (1, 1, 1), "red": (1, 0, 0), "green": (0, 0.5, 0), "blue": (0, 0, 1),
            "gray": (0.5, 0.5, 0.5), "grey": (0.5, 0.5, 0.5), "silver": (0.75, 0.75, 0.75), "yellow": (1, 1, 0),
            "orange": (1, 0.65, 0), "purple": (0.5, 0, 0.5), "brown": (0.65, 0.16, 0.16), "navy": (0, 0, 0.5),
            "maroon": (0.5, 0, 0), "olive": (0.5, 0.5, 0), "teal": (0, 0.5, 0.5), "darkred": (0.55, 0, 0),
            "darkgray": (0.66, 0.66, 0.66), "lightgray": (0.83, 0.83, 0.83), "gold": (1, 0.84, 0),
            "pink": (1, 0.75, 0.8), "cyan": (0, 1, 1), "magenta": (1, 0, 1), "lime": (0, 1, 0), "aqua": (0, 1, 1),
            "fuchsia": (1, 0, 1), "skyblue": (0.53, 0.81, 0.92), "crimson": (0.86, 0.08, 0.24), "ivory": (1, 1, 0.94),
            "beige": (0.96, 0.96, 0.86), "tan": (0.82, 0.71, 0.55), "khaki": (0.94, 0.9, 0.55), "indigo": (0.29, 0, 0.51),
            "violet": (0.93, 0.51, 0.93), "coral": (1, 0.5, 0.31), "salmon": (0.98, 0.5, 0.45), "darkblue": (0, 0, 0.55),
            "darkgreen": (0, 0.39, 0), "lightblue": (0.68, 0.85, 0.9), "lightgreen": (0.56, 0.93, 0.56), "dimgray": (0.41, 0.41, 0.41)
        ]
        var rgb: (CGFloat, CGFloat, CGFloat)?
        var alpha: CGFloat = 1
        if let value = named[raw] {
            rgb = value
        } else if raw.hasPrefix("#") {
            var hex = String(raw.dropFirst())
            if hex.count == 3 || hex.count == 4 { hex = hex.map { "\($0)\($0)" }.joined() }
            if hex.count >= 6, let number = UInt32(hex.prefix(6), radix: 16) {
                rgb = (CGFloat((number >> 16) & 0xFF) / 255, CGFloat((number >> 8) & 0xFF) / 255, CGFloat(number & 0xFF) / 255)
                if hex.count == 8, let a = UInt32(hex.suffix(2), radix: 16) { alpha = CGFloat(a) / 255 }
            }
        } else if raw.hasPrefix("rgb") {
            let inner = raw.drop { $0 != "(" }.dropFirst().prefix { $0 != ")" }
            let parts = inner.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" }).map(String.init)
            func channel(_ text: String) -> CGFloat {
                text.hasSuffix("%") ? CGFloat(Double(text.dropLast()) ?? 0) / 100 : CGFloat(Double(text) ?? 0) / 255
            }
            if parts.count >= 3 { rgb = (channel(parts[0]), channel(parts[1]), channel(parts[2])) }
            if parts.count >= 4 { alpha = CGFloat(Double(parts[3].replacingOccurrences(of: "%", with: "")) ?? 1) * (parts[3].hasSuffix("%") ? 0.01 : 1) }
        }
        guard let (r, g, b) = rgb else { return nil }
        return .some(CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r, g, b, alpha]))
    }

    static func apply(_ attributes: [String: String], to paint: inout Paint) {
        if let raw = attributes["fill"] {
            if raw.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("url(") {
                paint.fillRef = referenceID(raw)
            } else if color(raw, current: paint.fill) != nil {
                paint.fillRef = nil
            }
        }
        if let raw = attributes["stroke"] {
            if raw.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("url(") {
                paint.strokeRef = referenceID(raw)
            } else if color(raw, current: paint.stroke) != nil {
                paint.strokeRef = nil
            }
        }
        if let fill = color(attributes["fill"], current: paint.fill) { paint.fill = fill }
        if let stroke = color(attributes["stroke"], current: paint.stroke) { paint.stroke = stroke }
        if let width = length(attributes["stroke-width"]) { paint.strokeWidth = width }
        if let value = attributes["opacity"].flatMap({ Double($0) }) { paint.opacity *= CGFloat(value) }
        if let value = attributes["fill-opacity"].flatMap({ Double($0) }) { paint.fillOpacity = CGFloat(value) }
        if let value = attributes["stroke-opacity"].flatMap({ Double($0) }) { paint.strokeOpacity = CGFloat(value) }
        if let rule = attributes["fill-rule"]?.lowercased() { paint.evenOdd = rule == "evenodd" }
        if let size = length(attributes["font-size"]), size > 0 { paint.fontSize = size }
        if let family = attributes["font-family"]?.split(separator: ",").first {
            let name = family.trimmingCharacters(in: CharacterSet(charactersIn: "'\" "))
            if !name.isEmpty { paint.fontFamily = name }
        }
        if let weight = attributes["font-weight"]?.lowercased() {
            paint.fontBold = weight.contains("bold") || (Int(weight) ?? 400) >= 600
        }
        if let style = attributes["font-style"]?.lowercased() { paint.fontItalic = style == "italic" || style == "oblique" }
        if let anchor = attributes["text-anchor"]?.lowercased() { paint.textAnchor = anchor }
    }

    static func transform(_ value: String?) -> CGAffineTransform {
        guard let value, !value.isEmpty else { return .identity }
        var result = CGAffineTransform.identity
        var rest = Substring(value)
        while let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") {
            let name = rest[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " ,\n\t")).lowercased()
            let values = numbers(in: String(rest[rest.index(after: open)..<close]))
            var item = CGAffineTransform.identity
            switch name {
            case "matrix" where values.count == 6:
                item = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
            case "translate" where !values.isEmpty:
                item = CGAffineTransform(translationX: values[0], y: values.count > 1 ? values[1] : 0)
            case "scale" where !values.isEmpty:
                item = CGAffineTransform(scaleX: values[0], y: values.count > 1 ? values[1] : values[0])
            case "rotate" where !values.isEmpty:
                let angle = values[0] * .pi / 180
                if values.count == 3 {
                    item = CGAffineTransform(translationX: values[1], y: values[2]).rotated(by: angle).translatedBy(x: -values[1], y: -values[2])
                } else {
                    item = CGAffineTransform(rotationAngle: angle)
                }
            case "skewx" where !values.isEmpty:
                item = CGAffineTransform(a: 1, b: 0, c: tan(values[0] * .pi / 180), d: 1, tx: 0, ty: 0)
            case "skewy" where !values.isEmpty:
                item = CGAffineTransform(a: 1, b: tan(values[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
            default:
                break
            }
            // SVG 的 transform 列表从左到右依次作用于坐标系。
            result = item.concatenating(result)
            rest = rest[rest.index(after: close)...]
        }
        return result
    }

    // MARK: 绘制

    /// 不直接画的元素（只在被引用时用到）。
    static let referencedOnly: Set<String> = ["defs", "style", "title", "desc", "metadata", "clippath", "mask", "pattern", "symbol",
                                              "lineargradient", "radialgradient", "filter", "image", "foreignobject", "script", "marker"]

    static func draw(children parent: Element, paint: Paint, context: CGContext, document: Document, depth: Int, count: inout Int) {
        guard depth < 32 else { return }
        for element in parent.children().array() {
            count += 1
            guard count < 20_000 else { return }
            let tag = localTag(element)
            if referencedOnly.contains(tag) { continue }
            drawElement(element, tag: tag, paint: paint, context: context, document: document, depth: depth, count: &count)
        }
    }

    static func drawElement(_ element: Element, tag: String, paint: Paint, context: CGContext, document: Document, depth: Int, count: inout Int) {
        let attributes = document.attributes(element)
        if attributes["display"]?.lowercased() == "none" || attributes["visibility"]?.lowercased() == "hidden" { return }
        var own = paint
        apply(attributes, to: &own)
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(transform(attributes["transform"]))
        if let clip = document.element(attributes["clip-path"]), localTag(clip) == "clippath" {
            let path = CGMutablePath()
            for child in clip.children().array() {
                let childAttributes = document.attributes(child)
                if let shape = shape(localTag(child), childAttributes) { path.addPath(shape, transform: transform(childAttributes["transform"])) }
            }
            if !path.isEmpty {
                context.addPath(path)
                context.clip()
            }
        }
        func body(_ target: CGContext, _ count: inout Int) {
            switch tag {
            case "g", "svg", "a", "switch":
                draw(children: element, paint: own, context: target, document: document, depth: depth + 1, count: &count)
            case "use":
                drawUse(element, attributes: attributes, paint: own, context: target, document: document, depth: depth, count: &count)
            case "text":
                drawText(element, attributes: attributes, paint: own, context: target, document: document)
            default:
                if let path = shape(tag, attributes) { fillAndStroke(path, paint: own, context: target, document: document) }
            }
        }
        if let filter = document.element(attributes["filter"]), let effect = filterEffect(filter, document: document) {
            switch effect {
            case .shadow(let offset, let deviation, let color):
                let ctm = context.ctm
                let scale = sqrt(abs(ctm.a * ctm.d - ctm.b * ctm.c))
                let deviceOffset = CGSize(width: offset.width * ctm.a + offset.height * ctm.c,
                                          height: offset.width * ctm.b + offset.height * ctm.d)
                context.setShadow(offset: deviceOffset, blur: deviation * 2 * scale, color: color)
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                body(context, &count)
                context.endTransparencyLayer()
            case .blur(let deviation):
                if !drawBlurred(deviation: deviation, context: context, document: document, draw: { target in body(target, &count) }) {
                    body(context, &count)
                }
            }
        } else {
            body(context, &count)
        }
    }

    // MARK: 渐变

    static func fillAndStroke(_ path: CGPath, paint: Paint, context: CGContext, document: Document? = nil) {
        if let fill = paint.fill {
            if let document, let gradient = document.element(paint.fillRef.map { "#" + $0 }),
               drawGradient(gradient, clip: path, evenOdd: paint.evenOdd, stroked: false, opacity: paint.fillOpacity * paint.opacity,
                            context: context, document: document) {
                // 渐变已画。
            } else {
                context.addPath(path)
                context.setFillColor(fill.copy(alpha: fill.alpha * paint.fillOpacity * paint.opacity) ?? fill)
                context.fillPath(using: paint.evenOdd ? .evenOdd : .winding)
            }
        }
        if let stroke = paint.stroke, paint.strokeWidth > 0 {
            if let document, let gradient = document.element(paint.strokeRef.map { "#" + $0 }) {
                context.saveGState()
                context.setLineWidth(paint.strokeWidth)
                context.addPath(path)
                context.replacePathWithStrokedPath()
                let outline = context.path
                context.restoreGState()
                if let outline, drawGradient(gradient, clip: outline, evenOdd: false, stroked: true,
                                             opacity: paint.strokeOpacity * paint.opacity, context: context, document: document,
                                             box: path.boundingBoxOfPath) {
                    return
                }
            }
            context.addPath(path)
            context.setStrokeColor(stroke.copy(alpha: stroke.alpha * paint.strokeOpacity * paint.opacity) ?? stroke)
            context.setLineWidth(paint.strokeWidth)
            context.strokePath()
        }
    }

    /// 渐变的属性和色标：沿 href 链合并（引用的渐变提供缺省值和色标）。
    static func gradientDefinition(_ element: Element, document: Document) -> (tag: String, attributes: [String: String], stops: [Element]) {
        var chain: [Element] = [element]
        var current = element
        while chain.count < 8, let next = document.element(lowercasedAttributes(current)["href"] ?? lowercasedAttributes(current)["xlink:href"]),
              !chain.contains(where: { $0 === next }) {
            chain.append(next)
            current = next
        }
        var attributes: [String: String] = [:]
        for item in chain.reversed() { attributes.merge(lowercasedAttributes(item)) { $1 } }
        let stops = chain.lazy.map { $0.children().array().filter { localTag($0) == "stop" } }.first { !$0.isEmpty } ?? []
        return (localTag(element), attributes, stops)
    }

    /// 在 clip 路径里画渐变；box 是渐变 objectBoundingBox 的参考框（默认 clip 的外框）。没画（不是渐变、没有色标）返回 false。
    @discardableResult
    static func drawGradient(_ element: Element, clip: CGPath, evenOdd: Bool, stroked: Bool, opacity: CGFloat,
                             context: CGContext, document: Document, box: CGRect? = nil) -> Bool {
        let definition = gradientDefinition(element, document: document)
        guard definition.tag == "lineargradient" || definition.tag == "radialgradient" else { return false }
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        for stop in definition.stops {
            let a = document.attributes(stop)
            var offset: CGFloat = 0
            if let raw = a["offset"]?.trimmingCharacters(in: .whitespaces) {
                offset = raw.hasSuffix("%") ? CGFloat(Double(raw.dropLast()) ?? 0) / 100 : CGFloat(Double(raw) ?? 0)
            }
            offset = min(max(offset, locations.last ?? 0), 1)
            var stopColor = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [0, 0, 0, 1])!
            if case .some(.some(let value)) = color(a["stop-color"], current: nil) { stopColor = value }
            let stopOpacity = CGFloat(Double(a["stop-opacity"] ?? "") ?? 1)
            colors.append(stopColor.copy(alpha: stopColor.alpha * stopOpacity * opacity) ?? stopColor)
            locations.append(offset)
        }
        guard !colors.isEmpty else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(clip)
        if evenOdd { context.clip(using: .evenOdd) } else { context.clip() }
        if colors.count == 1 {
            context.setFillColor(colors[0])
            context.fill(clip.boundingBoxOfPath)
            return true
        }
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations) else { return false }
        let bounds = box ?? clip.boundingBoxOfPath
        let attributes = definition.attributes
        let objectBox = (attributes["gradientunits"] ?? "").lowercased() != "userspaceonuse"
        if objectBox {
            guard bounds.width > 0.0001, bounds.height > 0.0001 else {
                context.setFillColor(colors[colors.count / 2])
                context.fill(clip.boundingBoxOfPath)
                return true
            }
            context.concatenate(CGAffineTransform(a: bounds.width, b: 0, c: 0, d: bounds.height, tx: bounds.minX, ty: bounds.minY))
        }
        context.concatenate(transform(attributes["gradienttransform"]))
        func coordinate(_ key: String, _ fallback: CGFloat, horizontal: Bool) -> CGFloat {
            guard let raw = attributes[key]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return fallback }
            if raw.hasSuffix("%"), let number = Double(raw.dropLast()) {
                let base: CGFloat = objectBox ? 1 : (horizontal ? document.viewport.width : document.viewport.height)
                return CGFloat(number) / 100 * base
            }
            return length(raw) ?? fallback
        }
        let options: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        let width: CGFloat = objectBox ? 1 : document.viewport.width
        let height: CGFloat = objectBox ? 1 : document.viewport.height
        if definition.tag == "lineargradient" {
            let start = CGPoint(x: coordinate("x1", 0, horizontal: true), y: coordinate("y1", 0, horizontal: false))
            let end = CGPoint(x: coordinate("x2", width, horizontal: true), y: coordinate("y2", 0, horizontal: false))
            context.drawLinearGradient(gradient, start: start, end: end, options: options)
        } else {
            let center = CGPoint(x: coordinate("cx", width / 2, horizontal: true), y: coordinate("cy", height / 2, horizontal: false))
            let radius = coordinate("r", objectBox ? 0.5 : hypot(width, height) / sqrt(2) / 2, horizontal: true)
            let focus = CGPoint(x: coordinate("fx", center.x, horizontal: true), y: coordinate("fy", center.y, horizontal: false))
            context.drawRadialGradient(gradient, startCenter: focus, startRadius: 0, endCenter: center, endRadius: max(radius, 0.0001),
                                       options: options)
        }
        return true
    }

    // MARK: <use> / <symbol>

    static func drawUse(_ element: Element, attributes: [String: String], paint: Paint, context: CGContext, document: Document,
                        depth: Int, count: inout Int) {
        guard depth < 24, let target = document.element(attributes["href"] ?? attributes["xlink:href"]),
              !target.parents().array().contains(where: { $0 === element }), target !== element else { return }
        context.translateBy(x: length(attributes["x"]) ?? 0, y: length(attributes["y"]) ?? 0)
        let tag = localTag(target)
        if tag == "symbol" || tag == "svg" {
            let targetAttributes = document.attributes(target)
            if let box = viewBox(targetAttributes["viewbox"]), box.width > 0, box.height > 0 {
                let width = length(attributes["width"]) ?? length(targetAttributes["width"]) ?? box.width
                let height = length(attributes["height"]) ?? length(targetAttributes["height"]) ?? box.height
                let factor = min(width / box.width, height / box.height)
                context.translateBy(x: (width - box.width * factor) / 2, y: (height - box.height * factor) / 2)
                context.scaleBy(x: factor, y: factor)
                context.translateBy(x: -box.minX, y: -box.minY)
            }
            var own = paint
            var inherited = targetAttributes
            inherited["transform"] = nil
            apply(inherited, to: &own)
            draw(children: target, paint: own, context: context, document: document, depth: depth + 1, count: &count)
        } else if !referencedOnly.contains(tag) {
            count += 1
            drawElement(target, tag: tag, paint: paint, context: context, document: document, depth: depth + 1, count: &count)
        }
    }

    // MARK: 文字

    static func font(for paint: Paint) -> CTFont {
        let size = max(paint.fontSize, 1)
        var font: CTFont
        let generic = ["serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui"]
        if let family = paint.fontFamily, !generic.contains(family.lowercased()) {
            font = CTFontCreateWithName(family as CFString, size, nil)
        } else if paint.fontFamily?.lowercased() == "serif" {
            font = CTFontCreateWithName("Songti SC" as CFString, size, nil)
        } else {
            font = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        }
        var traits: CTFontSymbolicTraits = []
        if paint.fontBold { traits.insert(.traitBold) }
        if paint.fontItalic { traits.insert(.traitItalic) }
        if !traits.isEmpty, let styled = CTFontCreateCopyWithSymbolicTraits(font, size, nil, traits, traits) { font = styled }
        return font
    }

    static func textLine(_ text: String, paint: Paint) -> CTLine {
        var attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font(for: paint)]
        let color = paint.fill ?? CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [0, 0, 0, 0])!
        attributes[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = color.copy(alpha: color.alpha * paint.fillOpacity * paint.opacity) ?? color
        if let stroke = paint.stroke, paint.strokeWidth > 0, paint.fill == nil {
            attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = stroke
            attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = NSNumber(value: Double(paint.strokeWidth / max(paint.fontSize, 1) * 100))
        }
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    /// <text> / <tspan>：一段段文字依次往后排（x / y 绝对位置，dx / dy 相对移动），text-anchor 按整段宽度对齐。
    static func drawText(_ element: Element, attributes: [String: String], paint: Paint, context: CGContext, document: Document) {
        struct Piece { var text: String; var paint: Paint; var x: CGFloat?; var y: CGFloat?; var dx: CGFloat; var dy: CGFloat }
        var pieces: [Piece] = []
        func collect(_ node: Element, paint: Paint, first: Bool, depth: Int) {
            guard depth < 8 else { return }
            let a = first ? attributes : document.attributes(node)
            var own = paint
            if !first { apply(a, to: &own) }
            var x = numbers(in: a["x"] ?? "").first
            var y = numbers(in: a["y"] ?? "").first
            var dx = numbers(in: a["dx"] ?? "").first ?? 0
            var dy = numbers(in: a["dy"] ?? "").first ?? 0
            for child in node.getChildNodes() {
                if let textNode = child as? TextNode {
                    let value = textNode.getWholeText().replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
                    let collapsed = value.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
                    guard !collapsed.isEmpty else { continue }
                    pieces.append(Piece(text: collapsed, paint: own, x: x, y: y, dx: dx, dy: dy))
                    x = nil; y = nil; dx = 0; dy = 0
                } else if let childElement = child as? Element, ["tspan", "a", "textpath"].contains(localTag(childElement)) {
                    if x != nil || y != nil || dx != 0 || dy != 0 {
                        pieces.append(Piece(text: "", paint: own, x: x, y: y, dx: dx, dy: dy))
                        x = nil; y = nil; dx = 0; dy = 0
                    }
                    collect(childElement, paint: own, first: false, depth: depth + 1)
                }
            }
        }
        collect(element, paint: paint, first: true, depth: 0)
        guard !pieces.isEmpty else { return }
        // 先算出每段的位置（第一段没写 x / y 时从 0 开始）。
        var pen = CGPoint.zero
        var placed: [(line: CTLine, origin: CGPoint, width: CGFloat)] = []
        var lineStart = 0
        func alignLine(upTo end: Int) {
            guard lineStart < end else { return }
            let anchor = pieces[lineStart].paint.textAnchor
            guard anchor == "middle" || anchor == "end" else { return }
            let left = placed[lineStart..<end].map { $0.origin.x }.min() ?? 0
            let right = placed[lineStart..<end].map { $0.origin.x + $0.width }.max() ?? 0
            let shift = anchor == "middle" ? (right - left) / 2 : right - left
            for index in lineStart..<end { placed[index].origin.x -= shift }
        }
        for (index, piece) in pieces.enumerated() {
            if piece.x != nil, index > 0 {
                alignLine(upTo: index)
                lineStart = index
            }
            if let x = piece.x { pen.x = x }
            if let y = piece.y { pen.y = y }
            pen.x += piece.dx
            pen.y += piece.dy
            let line = textLine(piece.text, paint: piece.paint)
            let width = piece.text.isEmpty ? 0 : CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            placed.append((line, pen, width))
            pen.x += width
        }
        alignLine(upTo: placed.count)
        for (index, item) in placed.enumerated() where !pieces[index].text.isEmpty {
            context.saveGState()
            context.textMatrix = .identity
            context.translateBy(x: item.origin.x, y: item.origin.y)
            // SVG 坐标 y 向下：文字要再翻回来，基线在 y。
            context.scaleBy(x: 1, y: -1)
            context.textPosition = .zero
            CTLineDraw(item.line, context)
            context.restoreGState()
        }
    }

    // MARK: 滤镜

    enum FilterEffect {
        case blur(CGFloat)
        case shadow(CGSize, CGFloat, CGColor)
    }

    /// 认得的滤镜：feDropShadow；feGaussianBlur（只模糊自己）；feOffset + feGaussianBlur（+ feFlood）+ feMerge 的投影写法。
    static func filterEffect(_ filter: Element, document: Document) -> FilterEffect? {
        guard localTag(filter) == "filter" else { return nil }
        let primitives = filter.children().array()
        var deviation: CGFloat?
        var blurInput = ""
        var offset = CGSize.zero
        var hasOffset = false
        var merges = false
        var shadowColor = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [0, 0, 0, 0.5])!
        for primitive in primitives {
            let a = document.attributes(primitive)
            switch localTag(primitive) {
            case "fedropshadow":
                var color = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [0, 0, 0, 1])!
                if case .some(.some(let value)) = self.color(a["flood-color"], current: nil) { color = value }
                let opacity = CGFloat(Double(a["flood-opacity"] ?? "") ?? 1)
                return .shadow(CGSize(width: length(a["dx"]) ?? 2, height: length(a["dy"]) ?? 2),
                               numbers(in: a["stddeviation"] ?? "2").first ?? 2,
                               color.copy(alpha: color.alpha * opacity) ?? color)
            case "fegaussianblur":
                deviation = numbers(in: a["stddeviation"] ?? "").first ?? 0
                blurInput = (a["in"] ?? "").lowercased()
            case "feoffset":
                offset = CGSize(width: length(a["dx"]) ?? 0, height: length(a["dy"]) ?? 0)
                hasOffset = true
            case "feflood":
                if case .some(.some(let value)) = self.color(a["flood-color"], current: nil) {
                    let opacity = CGFloat(Double(a["flood-opacity"] ?? "") ?? 1)
                    shadowColor = value.copy(alpha: value.alpha * opacity) ?? value
                }
            case "femerge":
                merges = primitive.children().array().contains { (document.attributes($0)["in"] ?? "").lowercased() == "sourcegraphic" }
            default:
                break
            }
        }
        guard let deviation, deviation >= 0 else { return nil }
        if merges || hasOffset || blurInput == "sourcealpha" {
            return .shadow(offset, deviation, shadowColor)
        }
        return deviation > 0 ? .blur(deviation) : nil
    }

    /// 高斯模糊：把元素画到同样大小的一层位图上，用 Core Image 模糊后贴回来。
    static func drawBlurred(deviation: CGFloat, context: CGContext, document: Document, draw: (CGContext) -> Void) -> Bool {
        #if canImport(CoreImage)
        let width = Int(document.pixelSize.width), height = Int(document.pixelSize.height)
        guard width > 0, height > 0, let layer = makeContext(width: width, height: height) else { return false }
        let ctm = context.ctm
        layer.concatenate(ctm)
        layer.setLineJoin(.round)
        draw(layer)
        guard let image = layer.makeImage() else { return false }
        let scale = sqrt(abs(ctm.a * ctm.d - ctm.b * ctm.c))
        let input = CIImage(cgImage: image)
        let output = input.clampedToExtent().applyingGaussianBlur(sigma: Double(deviation * scale)).cropped(to: input.extent)
        guard let blurred = blurContext.createCGImage(output, from: input.extent) else { return false }
        context.saveGState()
        context.concatenate(ctm.inverted())
        context.draw(blurred, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.restoreGState()
        return true
        #else
        return false
        #endif
    }

    #if canImport(CoreImage)
    nonisolated(unsafe) static let blurContext = CIContext(options: [.useSoftwareRenderer: false])
    #endif

    static func shape(_ tag: String, _ a: [String: String]) -> CGPath? {
        func value(_ key: String) -> CGFloat { length(a[key]) ?? 0 }
        switch tag {
        case "path":
            return a["d"].flatMap { path(from: $0) }
        case "rect":
            let rect = CGRect(x: value("x"), y: value("y"), width: value("width"), height: value("height"))
            guard rect.width > 0, rect.height > 0 else { return nil }
            var rx = length(a["rx"]) ?? length(a["ry"]) ?? 0
            var ry = length(a["ry"]) ?? rx
            rx = min(rx, rect.width / 2); ry = min(ry, rect.height / 2)
            return rx > 0 || ry > 0 ? CGPath(roundedRect: rect, cornerWidth: rx, cornerHeight: ry, transform: nil) : CGPath(rect: rect, transform: nil)
        case "circle":
            let r = value("r")
            guard r > 0 else { return nil }
            return CGPath(ellipseIn: CGRect(x: value("cx") - r, y: value("cy") - r, width: r * 2, height: r * 2), transform: nil)
        case "ellipse":
            let rx = value("rx"), ry = value("ry")
            guard rx > 0, ry > 0 else { return nil }
            return CGPath(ellipseIn: CGRect(x: value("cx") - rx, y: value("cy") - ry, width: rx * 2, height: ry * 2), transform: nil)
        case "line":
            let path = CGMutablePath()
            path.move(to: CGPoint(x: value("x1"), y: value("y1")))
            path.addLine(to: CGPoint(x: value("x2"), y: value("y2")))
            return path
        case "polyline", "polygon":
            let points = numbers(in: a["points"] ?? "")
            guard points.count >= 4 else { return nil }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: points[0], y: points[1]))
            var index = 2
            while index + 1 < points.count {
                path.addLine(to: CGPoint(x: points[index], y: points[index + 1]))
                index += 2
            }
            if tag == "polygon" { path.closeSubpath() }
            return path
        default:
            return nil
        }
    }

    /// 路径数据（M L H V C S Q T A Z，大小写）。
    static func path(from data: String) -> CGPath? {
        var scanner = PathScanner(data)
        let path = CGMutablePath()
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?
        var lastQuadControl: CGPoint?
        var command: Character = "M"
        var guardCount = 0
        while !scanner.isAtEnd, guardCount < 100_000 {
            guardCount += 1
            if let next = scanner.command() { command = next } else if scanner.peekNumber() == false { scanner.skipOne(); continue }
            let relative = command.isLowercase
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y) }
            switch command.uppercased() {
            case "M":
                guard let x = scanner.number(), let y = scanner.number() else { return path.isEmpty ? nil : path }
                current = point(x, y); start = current
                path.move(to: current)
                command = relative ? "l" : "L"
                lastControl = nil; lastQuadControl = nil
            case "L":
                guard let x = scanner.number(), let y = scanner.number() else { return path }
                current = point(x, y)
                if path.isEmpty { path.move(to: current) } else { path.addLine(to: current) }
                lastControl = nil; lastQuadControl = nil
            case "H":
                guard let x = scanner.number() else { return path }
                current = CGPoint(x: relative ? current.x + x : x, y: current.y)
                path.addLine(to: current)
                lastControl = nil; lastQuadControl = nil
            case "V":
                guard let y = scanner.number() else { return path }
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: current)
                lastControl = nil; lastQuadControl = nil
            case "C":
                guard let x1 = scanner.number(), let y1 = scanner.number(), let x2 = scanner.number(), let y2 = scanner.number(),
                      let x = scanner.number(), let y = scanner.number() else { return path }
                let c1 = point(x1, y1), c2 = point(x2, y2), end = point(x, y)
                path.addCurve(to: end, control1: c1, control2: c2)
                current = end; lastControl = c2; lastQuadControl = nil
            case "S":
                guard let x2 = scanner.number(), let y2 = scanner.number(), let x = scanner.number(), let y = scanner.number() else { return path }
                let c1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                let c2 = point(x2, y2), end = point(x, y)
                path.addCurve(to: end, control1: c1, control2: c2)
                current = end; lastControl = c2; lastQuadControl = nil
            case "Q":
                guard let x1 = scanner.number(), let y1 = scanner.number(), let x = scanner.number(), let y = scanner.number() else { return path }
                let c = point(x1, y1), end = point(x, y)
                path.addQuadCurve(to: end, control: c)
                current = end; lastQuadControl = c; lastControl = nil
            case "T":
                guard let x = scanner.number(), let y = scanner.number() else { return path }
                let c = lastQuadControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                let end = point(x, y)
                path.addQuadCurve(to: end, control: c)
                current = end; lastQuadControl = c; lastControl = nil
            case "A":
                guard let rx = scanner.number(), let ry = scanner.number(), let rotation = scanner.number(),
                      let large = scanner.flag(), let sweep = scanner.flag(), let x = scanner.number(), let y = scanner.number() else { return path }
                let end = point(x, y)
                addArc(to: path, from: current, to: end, rx: abs(rx), ry: abs(ry), rotation: rotation, large: large, sweep: sweep)
                current = end; lastControl = nil; lastQuadControl = nil
            case "Z":
                path.closeSubpath()
                current = start
                lastControl = nil; lastQuadControl = nil
                // Z 后面直接跟数字时按 L 处理（容错）。
                command = relative ? "l" : "L"
                if scanner.peekNumber() == false { continue }
            default:
                scanner.skipOne()
            }
        }
        return path.isEmpty ? nil : path
    }

    /// 椭圆弧（端点参数 → 圆心参数，SVG 规范 F.6.5），用三次贝塞尔近似。
    static func addArc(to path: CGMutablePath, from p0: CGPoint, to p1: CGPoint, rx inRx: CGFloat, ry inRy: CGFloat,
                       rotation: CGFloat, large: Bool, sweep: Bool) {
        guard p0 != p1 else { return }
        var rx = inRx, ry = inRy
        guard rx > 0, ry > 0 else { path.addLine(to: p1); return }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1p = cosPhi * dx + sinPhi * dy
        let y1p = -sinPhi * dx + cosPhi * dy
        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        if lambda > 1 { rx *= sqrt(lambda); ry *= sqrt(lambda) }
        let numerator = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
        let denominator = rx * rx * y1p * y1p + ry * ry * x1p * x1p
        var coefficient = denominator == 0 ? 0 : sqrt(max(numerator / denominator, 0))
        if large == sweep { coefficient = -coefficient }
        let cxp = coefficient * rx * y1p / ry
        let cyp = -coefficient * ry * x1p / rx
        let cx = cosPhi * cxp - sinPhi * cyp + (p0.x + p1.x) / 2
        let cy = sinPhi * cxp + cosPhi * cyp + (p0.y + p1.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let sign: CGFloat = ux * vy - uy * vx < 0 ? -1 : 1
            let dot = ux * vx + uy * vy
            let length = sqrt(ux * ux + uy * uy) * sqrt(vx * vx + vy * vy)
            return sign * acos(min(max(dot / max(length, 1e-9), -1), 1))
        }
        let theta1 = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
        var delta = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
        if !sweep && delta > 0 { delta -= 2 * .pi } else if sweep && delta < 0 { delta += 2 * .pi }
        let segments = max(Int(ceil(abs(delta) / (.pi / 2))), 1)
        let step = delta / CGFloat(segments)
        func point(_ t: CGFloat) -> CGPoint {
            CGPoint(x: cx + rx * cos(t) * cosPhi - ry * sin(t) * sinPhi, y: cy + rx * cos(t) * sinPhi + ry * sin(t) * cosPhi)
        }
        func derivative(_ t: CGFloat) -> CGPoint {
            CGPoint(x: -rx * sin(t) * cosPhi - ry * cos(t) * sinPhi, y: -rx * sin(t) * sinPhi + ry * cos(t) * cosPhi)
        }
        let k = 4 / 3 * tan(step / 4)
        var t = theta1
        for _ in 0..<segments {
            let start = point(t), end = point(t + step)
            let d1 = derivative(t), d2 = derivative(t + step)
            path.addCurve(to: end, control1: CGPoint(x: start.x + k * d1.x, y: start.y + k * d1.y),
                          control2: CGPoint(x: end.x - k * d2.x, y: end.y - k * d2.y))
            t += step
        }
    }

    /// 路径数据 / 数字列表的读取器。
    struct PathScanner {
        let characters: [Character]
        var index = 0

        init(_ text: String) { characters = Array(text) }

        var isAtEnd: Bool {
            mutating get {
                skipSeparators()
                return index >= characters.count
            }
        }

        mutating func skipSeparators() {
            while index < characters.count, characters[index] == " " || characters[index] == "," || characters[index] == "\n"
                    || characters[index] == "\t" || characters[index] == "\r" { index += 1 }
        }

        mutating func skipOne() { if index < characters.count { index += 1 } }

        mutating func command() -> Character? {
            skipSeparators()
            guard index < characters.count, "MmLlHhVvCcSsQqTtAaZz".contains(characters[index]) else { return nil }
            defer { index += 1 }
            return characters[index]
        }

        mutating func peekNumber() -> Bool {
            skipSeparators()
            guard index < characters.count else { return false }
            let c = characters[index]
            return c.isNumber || c == "-" || c == "+" || c == "."
        }

        mutating func flag() -> Bool? {
            skipSeparators()
            guard index < characters.count, characters[index] == "0" || characters[index] == "1" else { return nil }
            defer { index += 1 }
            return characters[index] == "1"
        }

        mutating func number() -> CGFloat? {
            skipSeparators()
            var text = ""
            var seenDot = false, seenExponent = false
            while index < characters.count {
                let c = characters[index]
                if c.isNumber && c.isASCII {
                    text.append(c)
                } else if (c == "-" || c == "+") && (text.isEmpty || text.last == "e" || text.last == "E") {
                    text.append(c)
                } else if c == ".", !seenDot, !seenExponent {
                    seenDot = true
                    text.append(c)
                } else if (c == "e" || c == "E"), !seenExponent, !text.isEmpty {
                    seenExponent = true
                    text.append(c)
                } else {
                    break
                }
                index += 1
            }
            guard !text.isEmpty, let value = Double(text) else { return nil }
            return CGFloat(value)
        }
    }
}

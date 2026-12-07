import CoreGraphics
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
            spineItems.append(EPUBSpineItem(
                index: spineItems.count, idref: idref, path: item.path,
                linear: node.attributes["linear"]?.lowercased() != "no",
                byteSize: max(Int(entry.uncompressedSize), 1)
            ))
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

/// 简单的 SVG 绘制（CoreGraphics）：path、rect、circle、ellipse、line、polyline、polygon、g，
/// 填充 / 描边 / 透明度 / transform / viewBox（xMidYMid meet）。不支持渐变、滤镜、文字、<use>，这些部分不画。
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
              let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        // SVG 坐标 y 向下：翻转。
        context.translateBy(x: 0, y: CGFloat(pixelHeight))
        context.scaleBy(x: scale, y: -scale)
        if let box = viewBox(attributes["viewbox"]), box.width > 0, box.height > 0 {
            let factor = min(size.width / box.width, size.height / box.height)
            context.translateBy(x: (size.width - box.width * factor) / 2, y: (size.height - box.height * factor) / 2)
            context.scaleBy(x: factor, y: factor)
            context.translateBy(x: -box.minX, y: -box.minY)
        }
        context.setLineJoin(.round)
        var paint = Paint()
        apply(attributes, to: &paint)
        var count = 0
        draw(children: root, paint: paint, context: context, depth: 0, count: &count)
        return context.makeImage()
    }

    // MARK: 解析

    static func rootElement(_ source: String) -> Element? {
        guard let document = try? SwiftSoup.parse(source, "", Parser.xmlParser()) else { return nil }
        return ((try? document.getElementsByTag("svg").first()) ?? nil)
            ?? document.children().array().first { $0.tagName().lowercased().hasSuffix("svg") }
    }

    static func lowercasedAttributes(_ element: Element) -> [String: String] {
        var result: [String: String] = [:]
        if let attributes = element.getAttributes() {
            for attribute in attributes.asList() {
                var key = attribute.getKey().lowercased()
                if let colon = key.lastIndex(of: ":"), key.hasPrefix("svg:") { key = String(key[key.index(after: colon)...]) }
                result[key] = attribute.getValue()
            }
        }
        // style="fill:red;stroke:#000"
        if let style = result["style"] {
            for item in style.split(separator: ";") {
                let parts = item.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2 { result[parts[0].lowercased()] = parts[1] }
            }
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
        if raw.hasPrefix("url(") { return .some(current ?? CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [0.5, 0.5, 0.5, 1])) }
        if raw == "currentcolor" || raw == "inherit" { return nil }
        let named: [String: (CGFloat, CGFloat, CGFloat)] = [
            "black": (0, 0, 0), "white": (1, 1, 1), "red": (1, 0, 0), "green": (0, 0.5, 0), "blue": (0, 0, 1),
            "gray": (0.5, 0.5, 0.5), "grey": (0.5, 0.5, 0.5), "silver": (0.75, 0.75, 0.75), "yellow": (1, 1, 0),
            "orange": (1, 0.65, 0), "purple": (0.5, 0, 0.5), "brown": (0.65, 0.16, 0.16), "navy": (0, 0, 0.5),
            "maroon": (0.5, 0, 0), "olive": (0.5, 0.5, 0), "teal": (0, 0.5, 0.5), "darkred": (0.55, 0, 0),
            "darkgray": (0.66, 0.66, 0.66), "lightgray": (0.83, 0.83, 0.83), "gold": (1, 0.84, 0)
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
        if let fill = color(attributes["fill"], current: paint.fill) { paint.fill = fill }
        if let stroke = color(attributes["stroke"], current: paint.stroke) { paint.stroke = stroke }
        if let width = length(attributes["stroke-width"]) { paint.strokeWidth = width }
        if let value = attributes["opacity"].flatMap({ Double($0) }) { paint.opacity *= CGFloat(value) }
        if let value = attributes["fill-opacity"].flatMap({ Double($0) }) { paint.fillOpacity = CGFloat(value) }
        if let value = attributes["stroke-opacity"].flatMap({ Double($0) }) { paint.strokeOpacity = CGFloat(value) }
        if let rule = attributes["fill-rule"]?.lowercased() { paint.evenOdd = rule == "evenodd" }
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

    static func draw(children parent: Element, paint: Paint, context: CGContext, depth: Int, count: inout Int) {
        guard depth < 32 else { return }
        for element in parent.children().array() {
            count += 1
            guard count < 20_000 else { return }
            var tag = element.tagName().lowercased()
            if let colon = tag.lastIndex(of: ":") { tag = String(tag[tag.index(after: colon)...]) }
            if ["defs", "style", "title", "desc", "metadata", "clippath", "mask", "pattern", "symbol", "lineargradient",
                "radialgradient", "filter", "text", "image", "use", "foreignobject", "script"].contains(tag) { continue }
            let attributes = lowercasedAttributes(element)
            if attributes["display"]?.lowercased() == "none" || attributes["visibility"]?.lowercased() == "hidden" { continue }
            var own = paint
            apply(attributes, to: &own)
            context.saveGState()
            context.concatenate(transform(attributes["transform"]))
            if tag == "g" || tag == "svg" || tag == "a" || tag == "switch" {
                draw(children: element, paint: own, context: context, depth: depth + 1, count: &count)
            } else if let path = shape(tag, attributes) {
                fillAndStroke(path, paint: own, context: context)
            }
            context.restoreGState()
        }
    }

    static func fillAndStroke(_ path: CGPath, paint: Paint, context: CGContext) {
        if let fill = paint.fill {
            context.addPath(path)
            context.setFillColor(fill.copy(alpha: fill.alpha * paint.fillOpacity * paint.opacity) ?? fill)
            context.fillPath(using: paint.evenOdd ? .evenOdd : .winding)
        }
        if let stroke = paint.stroke, paint.strokeWidth > 0 {
            context.addPath(path)
            context.setStrokeColor(stroke.copy(alpha: stroke.alpha * paint.strokeOpacity * paint.opacity) ?? stroke)
            context.setLineWidth(paint.strokeWidth)
            context.strokePath()
        }
    }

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

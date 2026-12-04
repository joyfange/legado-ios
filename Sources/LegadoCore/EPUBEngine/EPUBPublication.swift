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

    /// 解码后的图片（按最长边像素下采样并缓存），绘制页面时用。
    public func image(at path: String, maxPixel: Int = 2_048) -> CGImage? {
        let key = "\(path)|\(maxPixel)" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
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
        guard let doc = try? SwiftSoup.parse(text), let svg = try? doc.select("svg").first() else { return nil }
        if let box = try? svg.attr("viewBox"), !box.isEmpty {
            let numbers = box.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
            if numbers.count == 4, numbers[2] > 0, numbers[3] > 0 { return CGSize(width: numbers[2], height: numbers[3]) }
        }
        return nil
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

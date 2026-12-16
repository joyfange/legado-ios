import Compression
import CoreFoundation
import Foundation

public enum DuplicatePolicy: Sendable {
    case replace
    case skip
    case fail
}

public enum BookSourceImportError: Error, Equatable, LocalizedError {
    case emptyDocument
    case invalidDocument(String)
    case invalidSources([BookSourceIssue])
    case duplicate(String)

    public var errorDescription: String? {
        switch self {
        case .emptyDocument:
            return "导入内容为空"
        case .invalidDocument(let detail):
            return "无法解析书源 JSON：\(detail)"
        case .invalidSources(let issues):
            return issues.map(\.message).joined(separator: "；")
        case .duplicate(let url):
            return "书源已存在：\(url)"
        }
    }
}

public struct BookSourceImportResult: Sendable {
    public var sources: [BookSource]
    public var inserted: Int
    public var replaced: Int
    public var skipped: Int
    public var warnings: [BookSourceIssue]

    public init(
        sources: [BookSource],
        inserted: Int,
        replaced: Int,
        skipped: Int,
        warnings: [BookSourceIssue]
    ) {
        self.sources = sources
        self.inserted = inserted
        self.replaced = replaced
        self.skipped = skipped
        self.warnings = warnings
    }
}

public struct BookSourceImporter: Sendable {
    public static let maximumDocumentBytes = 50 * 1_024 * 1_024
    private let decoder: JSONDecoder

    public init() {
        decoder = JSONDecoder()
    }

    public struct RejectedSource: Sendable {
        public var source: BookSource
        public var issues: [BookSourceIssue]
    }

    public struct Inspection: Sendable {
        public var sources: [BookSource]
        public var rejected: [RejectedSource]
    }

    public func inspect(_ data: Data) throws -> Inspection {
        let cleaned = try normalizedData(data)
        let root: JSONValue
        do { root = try JSONValue.decode(data: cleaned) }
        catch { throw BookSourceImportError.invalidDocument(error.localizedDescription) }
        let entries: [JSONValue]
        switch Self.unwrapSources(root) {
        case .array(let array): entries = array
        case .object(let object): entries = [.object(object)]
        default: throw BookSourceImportError.invalidDocument("需要书源对象或数组")
        }
        guard !entries.isEmpty else { throw BookSourceImportError.emptyDocument }
        var sources: [BookSource] = []
        var rejected: [RejectedSource] = []
        for (index, entry) in entries.enumerated() {
            do {
                guard case .object = entry else { throw BookSourceImportError.invalidDocument("第 \(index + 1) 项不是对象") }
                let source = try decoder.decode(BookSource.self, from: JSONEncoder().encode(entry))
                let errors = BookSourceValidator.validate(source).filter { $0.severity == .error }
                if errors.isEmpty { sources.append(source) }
                else { rejected.append(.init(source: source, issues: errors)) }
            } catch {
                let placeholder = BookSource(bookSourceUrl: entry["bookSourceUrl"]?.stringValue ?? "",
                                             bookSourceName: entry["bookSourceName"]?.stringValue ?? "第 \(index + 1) 项")
                rejected.append(.init(source: placeholder, issues: [.init(severity: .error, code: "source.decode",
                    field: "[\(index)]", message: "第 \(index + 1) 项：\(error.localizedDescription)")]))
            }
        }
        return .init(sources: sources, rejected: rejected)
    }

    public func decode(_ data: Data) throws -> [BookSource] {
        let result = try inspect(data)
        guard result.rejected.isEmpty else { throw BookSourceImportError.invalidSources(result.rejected.flatMap(\.issues)) }
        return result.sources
    }

    public func normalizedData(_ data: Data) throws -> Data {
        guard data.count <= Self.maximumDocumentBytes else { throw BookSourceImportError.invalidDocument("书源文件超过 50 MB") }
        var cleaned = decodeText(stripUTF8BOM(decompressIfGzip(data)))
        guard cleaned.count <= Self.maximumDocumentBytes else { throw BookSourceImportError.invalidDocument("解压后书源超过 50 MB") }
        let text = String(decoding: cleaned, as: UTF8.self)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BookSourceImportError.emptyDocument
        }
        // 别的应用导出的书源：带注释、末尾多余逗号、包在代码块或说明文字里、整个 JSON 又被转义成一个字符串。
        // 严格解析通过时原样返回；不通过才清理，清理后能解析才采用。
        if (try? JSONSerialization.jsonObject(with: cleaned, options: [.fragmentsAllowed])) == nil {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let fixed = LenientJSONText.cleaned(trimmed) ?? LenientJSONText.extractJSON(trimmed) {
                cleaned = Data(fixed.utf8)
            }
        }
        if let object = try? JSONSerialization.jsonObject(with: cleaned, options: [.fragmentsAllowed]) as? String {
            let inner = object.trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.hasPrefix("[") || inner.hasPrefix("{"),
               (try? JSONSerialization.jsonObject(with: Data(inner.utf8), options: [])) != nil {
                cleaned = Data(inner.utf8)
            }
        }
        return cleaned
    }

    /// 包了一层的导出格式：`{"bookSources": [...]}`、`{"data": [...]}`、`{"code":0,"data":{"list":[...]}}`、
    /// 以书源地址为键的对象、被转义成字符串的 JSON。认不出时原样返回。
    static func unwrapSources(_ root: JSONValue, depth: Int = 0) -> JSONValue {
        guard depth < 4 else { return root }
        switch root {
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("[") || trimmed.hasPrefix("{"),
                  let inner = try? JSONValue.decode(data: Data(trimmed.utf8)) else { return root }
            return unwrapSources(inner, depth: depth + 1)
        case .array(let items):
            // 数组里的书源被转义成字符串：逐个解开。
            guard items.contains(where: { if case .string = $0 { return true } else { return false } }) else { return root }
            return .array(items.map { item in
                if case .string = item, case .object(let object) = unwrapSources(item, depth: depth + 1) { return .object(object) }
                return item
            })
        case .object(let object):
            if object["bookSourceUrl"] != nil || object["bookSourceName"] != nil || object["sourceUrls"] != nil { return root }
            for key in ["bookSources", "bookSource", "booksource", "booksources", "sources", "source", "data", "list", "items", "result", "rows"] {
                guard let value = object[key] else { continue }
                let unwrapped = unwrapSources(value, depth: depth + 1)
                switch unwrapped {
                case .array(let items) where items.contains(where: { Self.looksLikeSource($0) }): return unwrapped
                case .object where Self.looksLikeSource(unwrapped): return unwrapped
                default: continue
                }
            }
            // `{"https://a.com": {...书源}, "https://b.com": {...}}`
            let values = Array(object.values)
            if !values.isEmpty, values.allSatisfy({ Self.looksLikeSource($0) }) {
                return .array(values.sorted { ($0["bookSourceName"]?.stringValue ?? "") < ($1["bookSourceName"]?.stringValue ?? "") })
            }
            return root
        default:
            return root
        }
    }

    static func looksLikeSource(_ value: JSONValue) -> Bool {
        guard case .object(let object) = value else { return false }
        return object["bookSourceUrl"] != nil || (object["bookSourceName"] != nil && object["ruleSearch"] != nil)
    }

    public func prepare(
        data: Data,
        existing: [BookSource],
        duplicatePolicy: DuplicatePolicy = .replace
    ) throws -> BookSourceImportResult {
        let incoming = try decode(data)
        var fatalIssues: [BookSourceIssue] = []
        var warnings: [BookSourceIssue] = []
        for source in incoming {
            for issue in BookSourceValidator.validate(source) {
                if issue.severity == .error {
                    fatalIssues.append(issue)
                } else {
                    warnings.append(issue)
                }
            }
        }
        guard fatalIssues.isEmpty else {
            throw BookSourceImportError.invalidSources(fatalIssues)
        }

        var merged = existing
        var index = Dictionary(merged.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var inserted = 0
        var replaced = 0
        var skipped = 0

        for source in incoming {
            if let existingIndex = index[source.id] {
                switch duplicatePolicy {
                case .replace:
                    merged[existingIndex] = source
                    replaced += 1
                case .skip:
                    skipped += 1
                case .fail:
                    throw BookSourceImportError.duplicate(source.id)
                }
            } else {
                index[source.id] = merged.count
                merged.append(source)
                inserted += 1
            }
        }
        return .init(
            sources: merged,
            inserted: inserted,
            replaced: replaced,
            skipped: skipped,
            warnings: warnings
        )
    }

    private func stripUTF8BOM(_ data: Data) -> Data {
        let bom = Data([0xEF, 0xBB, 0xBF])
        return data.starts(with: bom) ? Data(data.dropFirst(3)) : data
    }

    private func decodeText(_ data: Data) -> Data {
        if let value = String(data: data, encoding: .utf8) { return Data(value.utf8) }
        if data.starts(with: [0xFF, 0xFE]), let value = String(data: data, encoding: .utf16LittleEndian) {
            return Data(value.utf8)
        }
        if data.starts(with: [0xFE, 0xFF]), let value = String(data: data, encoding: .utf16BigEndian) {
            return Data(value.utf8)
        }
        if let value = String(data: data, encoding: Self.gb18030Encoding) {
            return Data(value.utf8)
        }
        return data
    }

    private static var gb18030Encoding: String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    }

    private func decompressIfGzip(_ data: Data) -> Data {
        guard data.count > 10, data[0] == 0x1F, data[1] == 0x8B, data[2] == 0x08 else { return data }
        var offset = 10
        let flags = Int(data[3])
        if flags & 0x04 != 0 {
            guard offset + 2 <= data.count - 8 else { return data }
            let extraLength = Int(data[offset]) | (Int(data[offset + 1]) << 8)
            offset += 2 + extraLength
        }
        if flags & 0x08 != 0 {
            while offset < data.count, data[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 {
            while offset < data.count, data[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 { offset += 2 }
        guard offset < data.count - 8 else { return data }
        let payload = Data(data[offset..<data.count - min(8, data.count - offset)])
        return inflate(payload) ?? data
    }

    private func inflate(_ payload: Data) -> Data? {
        var capacity = max(payload.count * 4, 64 * 1_024)
        while capacity > 0, capacity <= Self.maximumDocumentBytes + 1 {
            let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            let produced = payload.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Int in
                guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    destination, capacity,
                    base, payload.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
            if produced > 0, produced < capacity {
                let result = Data(bytes: destination, count: produced)
                destination.deallocate()
                return result
            }
            destination.deallocate()
            guard produced == capacity, capacity <= Int.max / 2 else { return nil }
            capacity = min(capacity * 2, Self.maximumDocumentBytes + 1)
            if capacity == produced { return nil }
        }
        return nil
    }
}

/// 别的应用送来的文件（.json / .txt / 没有扩展名）里装的是什么配置：书源、订阅源、净化规则，
/// 或者一个导入链接。是书（TXT 正文、JSON 电子书）时为 nil，照旧按书导入。
public enum ImportedConfigurationKind: Equatable, Sendable {
    case bookSources
    case rssSources
    case replaceRules
    /// 整个文件只有一个导入链接（legado:// / yuedu:// 深链，或指向书源 JSON 的网址）。
    case link(String)
}

public enum ImportedConfigurationSniffer {
    /// 读文件时最多读这么多（书源合集很少超过 20 MB）。
    public static let maximumBytes = 32 * 1_024 * 1_024

    public static func kind(ofFile url: URL) -> ImportedConfigurationKind? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size <= maximumBytes,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return kind(of: data)
    }

    public static func kind(of data: Data) -> ImportedConfigurationKind? {
        // 先看开头：TXT 小说等大文件开头不是 JSON / 注释 / 代码块 / 链接时直接返回，不把整本书解析一遍。
        let isGzip = data.count > 2 && data[data.startIndex] == 0x1F && data[data.startIndex + 1] == 0x8B
        if !isGzip, data.count > 8_192 {
            let head = String(decoding: data.prefix(1_024), as: UTF8.self)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            guard let first = head.first, "[{\"/`".contains(first) else { return nil }
        }
        guard let normalized = try? BookSourceImporter().normalizedData(data) else { return nil }
        let text = String(decoding: normalized, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if let root = try? JSONValue.decode(data: normalized) {
            return kind(ofJSON: BookSourceImporter.unwrapSources(root))
        }
        // 只有一行的导入链接。
        guard !text.contains("\n"), text.count < 8_192 else { return nil }
        if ImportDeepLink.parse(text) != nil { return .link(text) }
        let lower = text.lowercased()
        if (lower.hasPrefix("http://") || lower.hasPrefix("https://")), !text.contains(" "),
           lower.contains(".json") || lower.contains("source") || lower.contains("yuedu") || lower.contains("legado") {
            return .link(text)
        }
        return nil
    }

    static func kind(ofJSON root: JSONValue) -> ImportedConfigurationKind? {
        let samples: [[String: JSONValue]]
        switch root {
        case .object(let object): samples = [object]
        case .array(let items):
            samples = items.prefix(8).compactMap { if case .object(let object) = $0 { return object } else { return nil } }
            // 一串链接：订阅清单。
            if samples.isEmpty, !items.isEmpty, items.allSatisfy({ ($0.stringValue.lowercased().hasPrefix("http")) }) {
                return .bookSources
            }
        default: return nil
        }
        guard !samples.isEmpty else { return nil }
        func has(_ keys: [String]) -> Bool { samples.contains { object in keys.contains { object[$0] != nil } } }
        if has(["bookSourceUrl", "bookSourceName", "ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent", "sourceUrls"]) {
            return .bookSources
        }
        if has(["sourceUrl", "ruleArticles", "sourceName"]) { return .rssSources }
        if samples.contains(where: { $0["pattern"] != nil && ($0["replacement"] != nil || $0["isRegex"] != nil) }) {
            return .replaceRules
        }
        return nil
    }
}

import Foundation

public enum RuleImportInput: Sendable, Equatable {
    case json(String)
    case remote(URL, withoutUserAgent: Bool)

    public static func parse(_ input: String, kind: String = "bookSource") throws -> Self {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("\u{FEFF}") { value = String(value.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        if value.hasPrefix("{"), value.hasSuffix("}") { return .json(value) }
        if value.hasPrefix("["), value.hasSuffix("]"),
           (try? JSONValue.decode(data: Data(value.utf8))) != nil || LenientJSONText.parses(value) {
            return .json(value)
        }
        if let link = ImportDeepLink.parse(value) { return try parse(link, kind: kind) }
        // 别的应用常把书源包在 Markdown 代码块里分享（```json … ```），或在 JSON 前后带说明文字 / 注释。
        if let embedded = LenientJSONText.extractJSON(value) { return .json(embedded) }
        if let start = value.range(of: "]("), value.hasSuffix(")") {
            value = String(value[start.upperBound..<value.index(before: value.endIndex)])
        }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "*`<> \n\r\t"))
        if let link = ImportDeepLink.parse(value) { return try parse(link, kind: kind) }
        let marker = "#requestWithoutUA"
        let withoutUA = value.hasSuffix(marker)
        if withoutUA { value = String(value.dropLast(marker.count)) }
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host?.isEmpty == false else {
            throw BookSourceImportError.invalidDocument("请输入 JSON、HTTP(S) 地址或 Legado 导入二维码")
        }
        return .remote(url, withoutUserAgent: withoutUA)
    }

    private static func parse(_ link: ImportDeepLink, kind: String) throws -> Self {
        let nested = link.source.lowercased()
        guard link.accepts(kind), !ImportDeepLink.schemes.contains(where: { nested.hasPrefix($0 + ":") }) else {
            throw BookSourceImportError.invalidDocument("二维码或深链类型不匹配，需要 \(kind)")
        }
        return try parse(link.source, kind: kind)
    }

    public func request() -> URLRequest? {
        guard case .remote(let url, let withoutUA) = self else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        if withoutUA { request.setValue("null", forHTTPHeaderField: "User-Agent") }
        return request
    }
}

/// 导入深链（参考 Yuedu-reader 的 BookSourceImportDeepLink，MPL-2.0，见 THIRD_PARTY_NOTICES.md）。
/// 认这些写法（`src` 或 `url` 参数放真正的书源地址或 JSON）：
///   legado://import/{auto,bookSource,bookSourceUrl,rssSource,replaceRule,…}?src=…   安卓阅读自己的写法
///   yuedu://import/{…}?src=…                                                       同上，换成 yuedu 协议
///   yuedu://booksource/importonline?src=…、legado://booksource/importonline?src=…  旧版阅读 / 书源网站常用
///   yuedu://rsssource/importonline?src=…、yuedu://replace/importonline?src=…
///   mojuanimport://import/…?src=…                                                   本应用自己的协议
/// `src` 里是没有编码的 JSON 时 URL 解析不了，按原文截取 `src=` 之后的部分再解码。
public struct ImportDeepLink: Sendable, Equatable {
    /// 小写的类型：auto、booksource、rsssource、replacerule、httptts、texttocrule、theme 等。
    public var kind: String
    public var source: String

    public static let schemes: Set<String> = ["legado", "yuedu", "mojuanimport"]

    public static func parse(_ value: String) -> ImportDeepLink? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = trimmed.range(of: "://") else { return nil }
        let scheme = trimmed[..<schemeEnd.lowerBound].lowercased()
        guard schemes.contains(scheme) else { return nil }
        let rest = trimmed[schemeEnd.upperBound...]
        let pathPart = rest.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let segments = pathPart.split(separator: "/").map { $0.lowercased() }
        guard let host = segments.first else { return nil }
        let kind: String
        switch host {
        case "import":
            kind = Self.normalizedKind(segments.count > 1 ? segments[1] : "auto")
        case "booksource", "rsssource", "replace", "replacerule", "httptts", "texttocrule", "dictrule":
            // 旧版写法：…://booksource/importonline?src=
            kind = Self.normalizedKind(host)
        default:
            return nil
        }
        guard let source = Self.sourceParameter(in: trimmed), !source.isEmpty else { return nil }
        return .init(kind: kind, source: source)
    }

    /// 这个深链能不能导入为 `requested` 类型（bookSource / replaceRule / rssSource …）。
    public func accepts(_ requested: String) -> Bool {
        kind == "auto" || kind == Self.normalizedKind(requested.lowercased())
    }

    static func normalizedKind(_ raw: String) -> String {
        switch raw.lowercased() {
        case "booksource", "booksourceurl", "booksources", "source": return "booksource"
        case "rsssource", "rsssourceurl", "rss": return "rsssource"
        case "replace", "replacerule", "replacerules": return "replacerule"
        default: return raw.lowercased()
        }
    }

    private static func sourceParameter(in link: String) -> String? {
        if let components = URLComponents(string: link),
           let value = components.queryItems?.first(where: { ["src", "url"].contains($0.name.lowercased()) })?.value,
           !value.isEmpty {
            return value
        }
        // URL 解析失败（src 里有没编码的 JSON、空格、中文）：手动截取。
        for name in ["src=", "url="] {
            guard let range = link.range(of: name, options: .caseInsensitive) else { continue }
            let before = link[..<range.lowerBound].last
            guard before == "?" || before == "&" else { continue }
            let raw = String(link[range.upperBound...])
            let decoded = raw.removingPercentEncoding ?? raw
            return decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
}

/// 宽松的 JSON 文本：别的应用导出的书源常带注释（// 或 /* */）、末尾多余的逗号、
/// Markdown 代码块、前后的说明文字。只有严格解析失败时才清理，清理后能解析才采用。
public enum LenientJSONText {
    /// 严格或清理后能解析。
    public static func parses(_ text: String) -> Bool {
        if (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) != nil { return true }
        return cleaned(text) != nil
    }

    /// 严格解析失败时返回清理后（能解析）的 JSON；本来就合法或清理不了时返回 nil。
    public static func cleaned(_ text: String) -> String? {
        let stripped = stripCommentsAndTrailingCommas(text)
        if stripped != text, (try? JSONSerialization.jsonObject(with: Data(stripped.utf8), options: [])) != nil {
            return stripped
        }
        return nil
    }

    /// 文本里嵌着的一段 JSON（代码块、前后说明文字）；整段本身就是 JSON 时返回 nil（交给调用方按原样处理）。
    public static func extractJSON(_ text: String) -> String? {
        var body = text
        if let fence = body.range(of: "```") {
            var inner = body[fence.upperBound...]
            if let newline = inner.firstIndex(of: "\n") { inner = inner[inner.index(after: newline)...] }
            if let close = inner.range(of: "```") { inner = inner[..<close.lowerBound] }
            body = String(inner)
        }
        let candidates: [(Character, Character)] = [("[", "]"), ("{", "}")]
        var best: String?
        for (open, close) in candidates {
            guard let start = body.firstIndex(of: open), let end = body.lastIndex(of: close), start < end else { continue }
            let slice = String(body[start...end])
            if slice == text.trimmingCharacters(in: .whitespacesAndNewlines) && body == text { continue }
            if (try? JSONSerialization.jsonObject(with: Data(slice.utf8), options: [])) != nil {
                if best == nil || slice.count > best!.count { best = slice }
            } else if let fixed = cleaned(slice) {
                if best == nil || fixed.count > best!.count { best = fixed }
            }
        }
        return best
    }

    /// 去掉字符串外的 // 行注释、/* */ 块注释，以及 `]` `}` 前多余的逗号。
    public static func stripCommentsAndTrailingCommas(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)
        var index = 0
        var inString = false
        var quote: Unicode.Scalar = "\""
        while index < scalars.count {
            let scalar = scalars[index]
            if inString {
                output.append(scalar)
                if scalar == "\\", index + 1 < scalars.count {
                    output.append(scalars[index + 1])
                    index += 2
                    continue
                }
                if scalar == quote { inString = false }
                index += 1
                continue
            }
            if scalar == "\"" {
                inString = true
                quote = scalar
                output.append(scalar)
                index += 1
                continue
            }
            if scalar == "/", index + 1 < scalars.count {
                let next = scalars[index + 1]
                if next == "/" {
                    index += 2
                    while index < scalars.count, scalars[index] != "\n" { index += 1 }
                    continue
                }
                if next == "*" {
                    index += 2
                    while index + 1 < scalars.count, !(scalars[index] == "*" && scalars[index + 1] == "/") { index += 1 }
                    index = min(index + 2, scalars.count)
                    continue
                }
            }
            if scalar == "," {
                var lookahead = index + 1
                var skippedComment = true
                while lookahead < scalars.count, skippedComment {
                    skippedComment = false
                    while lookahead < scalars.count, CharacterSet.whitespacesAndNewlines.contains(scalars[lookahead]) { lookahead += 1 }
                    if lookahead + 1 < scalars.count, scalars[lookahead] == "/", scalars[lookahead + 1] == "/" {
                        while lookahead < scalars.count, scalars[lookahead] != "\n" { lookahead += 1 }
                        skippedComment = true
                    } else if lookahead + 1 < scalars.count, scalars[lookahead] == "/", scalars[lookahead + 1] == "*" {
                        lookahead += 2
                        while lookahead + 1 < scalars.count, !(scalars[lookahead] == "*" && scalars[lookahead + 1] == "/") { lookahead += 1 }
                        lookahead = min(lookahead + 2, scalars.count)
                        skippedComment = true
                    }
                }
                if lookahead < scalars.count, scalars[lookahead] == "]" || scalars[lookahead] == "}" {
                    index += 1
                    continue
                }
            }
            output.append(scalar)
            index += 1
        }
        return String(output)
    }
}

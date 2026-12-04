import Foundation
import SwiftSoup

/// CSS 子集：选择器支持 标签 / .类 / #id / 组合（p.center）/ 后代与子代（div p、div > p）/ 逗号分组 / *，
/// 伪类、属性选择器、兄弟选择器的规则跳过。只取排版需要的属性，按「特异性 + 出现顺序」层叠，行内 style 最后覆盖。
struct EPUBStyleSheet: Sendable {
    struct Compound: Sendable, Equatable {
        var tag: String?
        var id: String?
        var classes: [String] = []
    }

    struct Rule: Sendable {
        let chain: [Compound]
        let specificity: Int
        let order: Int
        let declarations: [String: String]
    }

    /// @font-face：字体名 → 字体文件地址（解析时是相对 CSS 文件的原始地址，EPUBPublication 读样式表时换算成书内路径）。
    struct FontFace: Sendable, Equatable {
        var family: String
        var sources: [String]
        var bold: Bool = false
        var italic: Bool = false
    }

    var rules: [Rule] = []
    var fontFaces: [FontFace] = []
    /// @import 的样式表地址（相对本 CSS 文件）。
    var imports: [String] = []

    static func parse(_ source: String, orderOffset: Int = 0) -> EPUBStyleSheet {
        var sheet = EPUBStyleSheet()
        let css = stripComments(source)
        var order = orderOffset
        // 逐个「选择器 { 声明 }」读取；@media 等嵌套块里的规则也读（多数书只是给阅读器的通用样式），@font-face 跳过。
        func parseBlock(_ text: Substring) {
            var cursor = text.startIndex
            while cursor < text.endIndex {
                guard let open = text[cursor...].firstIndex(of: "{") else { return }
                let selectorText = text[cursor..<open].trimmingCharacters(in: .whitespacesAndNewlines)
                // 找到配对的右括号
                var depth = 0
                var close = open
                var scan = open
                while scan < text.endIndex {
                    if text[scan] == "{" { depth += 1 }
                    if text[scan] == "}" {
                        depth -= 1
                        if depth == 0 { close = scan; break }
                    }
                    scan = text.index(after: scan)
                }
                guard scan < text.endIndex else { return }
                let body = text[text.index(after: open)..<close]
                // 选择器前面可能有 @charset / @import 这类以分号结尾的语句：先拆出来，剩下的才是选择器。
                // （以前整段以 @ 开头就当成 at 规则跳过，main.css 开头的 body { } 因此整条丢失。）
                var statements = selectorText.components(separatedBy: ";")
                let cleaned = (statements.popLast() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                for statement in statements {
                    let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.lowercased().hasPrefix("@import"), let url = importURL(trimmed) { sheet.imports.append(url) }
                }
                if cleaned.hasPrefix("@") {
                    let lower = cleaned.lowercased()
                    if lower.hasPrefix("@media") || lower.hasPrefix("@supports") {
                        parseBlock(body)
                    } else if lower.hasPrefix("@font-face"), let face = fontFace(String(body)) {
                        sheet.fontFaces.append(face)
                    }
                } else {
                    let declarations = parseDeclarations(String(body))
                    if !declarations.isEmpty {
                        for selector in cleaned.split(separator: ",") {
                            guard let (chain, specificity) = parseSelector(String(selector)) else { continue }
                            sheet.rules.append(Rule(chain: chain, specificity: specificity, order: order, declarations: declarations))
                            order += 1
                        }
                    }
                }
                cursor = text.index(after: close)
            }
        }
        parseBlock(css[css.startIndex...])
        // 只有 @import、没有任何块的样式表
        if !css.contains("{") {
            for statement in css.components(separatedBy: ";") {
                let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.lowercased().hasPrefix("@import"), let url = importURL(trimmed) { sheet.imports.append(url) }
            }
        }
        return sheet
    }

    private static let quotes = CharacterSet(charactersIn: "'\" ")

    /// `@import url("a.css")` / `@import "a.css"` 里的地址。
    static func importURL(_ statement: String) -> String? {
        let rest = statement.dropFirst("@import".count).trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.lowercased().hasPrefix("url(") { return urls(in: rest).first }
        let value = (rest.split(separator: " ").first.map(String.init) ?? "").trimmingCharacters(in: quotes)
        return value.isEmpty ? nil : value
    }

    /// CSS 值里所有 url(...) 的地址。
    static func urls(in value: String) -> [String] {
        var result: [String] = []
        var search = value[value.startIndex...]
        while let range = search.range(of: "url(", options: .caseInsensitive) {
            guard let close = search[range.upperBound...].firstIndex(of: ")") else { break }
            let raw = search[range.upperBound..<close].trimmingCharacters(in: quotes)
            if !raw.isEmpty { result.append(raw) }
            search = search[search.index(after: close)...]
        }
        return result
    }

    /// @font-face 块：只收书里自带的字体文件（url），local() 是系统字体名，交给系统处理。
    static func fontFace(_ body: String) -> FontFace? {
        let declarations = parseDeclarations(body)
        guard let family = declarations["font-family"].map(unquote), !family.isEmpty, let src = declarations["src"] else { return nil }
        let sources = urls(in: src).filter {
            let lower = $0.lowercased()
            return !lower.hasPrefix("res:") && !lower.hasPrefix("file:") && !lower.hasPrefix("http")
        }
        guard !sources.isEmpty else { return nil }
        let weight = declarations["font-weight"]?.lowercased() ?? ""
        return FontFace(family: family, sources: sources,
                        bold: weight == "bold" || (Int(weight) ?? 400) >= 600,
                        italic: (declarations["font-style"]?.lowercased() ?? "").contains("italic"))
    }

    static func unquote(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: quotes)
    }

    /// font-family 列表（去掉引号）。
    static func families(_ value: String) -> [String] {
        value.split(separator: ",").map { unquote(String($0)) }.filter { !$0.isEmpty }
    }

    /// 书里自带的字体（按 font-family 列表顺序找第一个有字体文件的）。
    func embeddedFonts(for familyList: String) -> [FontFace] {
        Self.families(familyList).flatMap { family in
            fontFaces.filter { $0.family.caseInsensitiveCompare(family) == .orderedSame }
        }
    }

    static func stripComments(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        var iterator = text.makeIterator()
        var previous: Character?
        var inComment = false
        while let character = iterator.next() {
            if inComment {
                if previous == "*" && character == "/" { inComment = false; previous = nil; continue }
                previous = character
                continue
            }
            if previous == "/" && character == "*" {
                output.removeLast()
                inComment = true
                previous = nil
                continue
            }
            output.append(character)
            previous = character
        }
        return output
    }

    static func parseDeclarations(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in text.split(separator: ";") {
            guard let colon = part.firstIndex(of: ":") else { continue }
            let key = part[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var value = part[part.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = value.range(of: "!important", options: .caseInsensitive) {
                value.removeSubrange(range)
                value = value.trimmingCharacters(in: .whitespaces)
            }
            guard !key.isEmpty, !value.isEmpty else { continue }
            result[key] = value
        }
        expandShorthands(&result)
        return result
    }

    /// margin / padding 简写拆成上下左右；font 简写只取字号和粗细。
    static func expandShorthands(_ result: inout [String: String]) {
        for box in ["margin", "padding"] {
            guard let value = result[box] else { continue }
            let parts = value.split(whereSeparator: \.isWhitespace).map(String.init)
            let (top, right, bottom, left): (String, String, String, String)
            switch parts.count {
            case 1: (top, right, bottom, left) = (parts[0], parts[0], parts[0], parts[0])
            case 2: (top, right, bottom, left) = (parts[0], parts[1], parts[0], parts[1])
            case 3: (top, right, bottom, left) = (parts[0], parts[1], parts[2], parts[1])
            case 4: (top, right, bottom, left) = (parts[0], parts[1], parts[2], parts[3])
            default: continue
            }
            if result["\(box)-top"] == nil { result["\(box)-top"] = top }
            if result["\(box)-right"] == nil { result["\(box)-right"] = right }
            if result["\(box)-bottom"] == nil { result["\(box)-bottom"] = bottom }
            if result["\(box)-left"] == nil { result["\(box)-left"] = left }
        }
        if let font = result["font"] {
            for token in font.split(whereSeparator: \.isWhitespace).map(String.init) {
                let lower = token.lowercased()
                if lower == "bold" || lower == "bolder" || Int(lower).map({ $0 >= 600 }) == true { result["font-weight"] = result["font-weight"] ?? "bold" }
                if lower == "italic" || lower == "oblique" { result["font-style"] = result["font-style"] ?? "italic" }
                let sizePart = lower.split(separator: "/").first.map(String.init) ?? lower
                if sizePart.last?.isLetter == true || sizePart.hasSuffix("%"),
                   sizePart.first.map({ $0.isNumber || $0 == "." }) == true, result["font-size"] == nil {
                    result["font-size"] = sizePart
                }
            }
        }
    }

    static func parseSelector(_ text: String) -> ([Compound], Int)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(":"), !trimmed.contains("["),
              !trimmed.contains("+"), !trimmed.contains("~") else { return nil }
        let tokens = trimmed.replacingOccurrences(of: ">", with: " ").split(whereSeparator: \.isWhitespace)
        var chain: [Compound] = []
        var specificity = 0
        for token in tokens {
            var compound = Compound()
            var current = ""
            var mode: Character = "t"
            func flush() {
                guard !current.isEmpty else { return }
                switch mode {
                case "#": compound.id = current; specificity += 100
                case ".": compound.classes.append(current); specificity += 10
                default:
                    if current != "*" { compound.tag = current.lowercased(); specificity += 1 }
                }
                current = ""
            }
            for character in token {
                if character == "." || character == "#" {
                    flush()
                    mode = character
                } else {
                    current.append(character)
                }
            }
            flush()
            chain.append(compound)
        }
        return chain.isEmpty ? nil : (chain, specificity)
    }

    static func matches(_ compound: Compound, _ element: Element) -> Bool {
        if let tag = compound.tag, element.tagName().lowercased() != tag { return false }
        if let id = compound.id, element.id() != id { return false }
        if !compound.classes.isEmpty {
            let classes = Set(((try? element.className()) ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
            for name in compound.classes where !classes.contains(name) { return false }
        }
        return true
    }

    static func matches(_ chain: [Compound], _ element: Element) -> Bool {
        guard let last = chain.last, matches(last, element) else { return false }
        var remaining = chain.dropLast()
        var ancestor = element.parent()
        while let compound = remaining.last {
            guard let node = ancestor else { return false }
            if matches(compound, node) { remaining = remaining.dropLast() }
            ancestor = node.parent()
        }
        return true
    }

    /// 元素命中的全部声明（已层叠）。
    func declarations(for element: Element) -> [String: String] {
        var hits: [Rule] = []
        for rule in rules where Self.matches(rule.chain, element) { hits.append(rule) }
        hits.sort { $0.specificity == $1.specificity ? $0.order < $1.order : $0.specificity < $1.specificity }
        var result: [String: String] = [:]
        for rule in hits { result.merge(rule.declarations) { _, new in new } }
        return result
    }

    mutating func append(_ other: EPUBStyleSheet) {
        let offset = (rules.map(\.order).max() ?? -1) + 1
        rules.append(contentsOf: other.rules.map {
            Rule(chain: $0.chain, specificity: $0.specificity, order: $0.order + offset, declarations: $0.declarations)
        })
        for face in other.fontFaces where !fontFaces.contains(face) { fontFaces.append(face) }
    }
}

/// CSS 长度换算：结果以 em（相对当前字号）表示。
enum EPUBCSSLength {
    static func em(_ value: String?, fontSize: Double, percentBase: Double? = nil) -> Double? {
        guard var text = value?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else { return nil }
        if text == "0" { return 0 }
        if text == "auto" || text == "inherit" || text == "initial" || text == "normal" { return nil }
        let units: [(String, Double)] = [("rem", 1), ("em", 1), ("px", 1.0 / 16), ("pt", 1.0 / 12), ("ex", 0.5), ("ch", 0.5), ("%", 0)]
        for (unit, factor) in units where text.hasSuffix(unit) {
            text.removeLast(unit.count)
            guard let number = Double(text.trimmingCharacters(in: .whitespaces)) else { return nil }
            if unit == "%" {
                // 百分比：字号相对父级；边距、缩进相对宽度（这里按 1em≈每行 1/30 宽度粗略换算）。
                return percentBase.map { number / 100 * $0 } ?? number / 100
            }
            return number * factor
        }
        return Double(text).map { $0 / 16 }
    }
}

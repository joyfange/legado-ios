import Foundation
import Kanna
import SwiftSoup

/// 一次“页面处理”（详情页、某一页目录、某一页正文、一次发现/搜索结果页）内的解析缓存。
///
/// 同一页面的多条规则以前各自把整页（或同一行片段）重新解析一遍；在作用域内同一段 HTML
/// 只解析一次，后续规则复用同一棵 DOM。只缓存“解析”这一步：规则仍按原样在解析结果上执行，
/// 输出与不缓存时逐字相同；会修改 DOM 的取值（`@html` 删除 script/style）不走缓存。
///
/// 线程安全说明：SwiftSoup/Kanna 的文档对象不是线程安全的（读取也会改内部缓存）。作用域通过
/// `@TaskLocal` 绑定，只在顺序执行的入口处建立；并发的子任务必须各自 `withValue` 新建作用域
/// （TaskLocal 会被子任务继承）。内部字典另外加锁，防止误用时字典本身损坏。
public final class HTMLDocumentScope: @unchecked Sendable {
    @TaskLocal public static var current: HTMLDocumentScope?

    private struct Key: Hashable {
        let html: String
        let baseURL: String
        let isFragment: Bool
    }

    private let lock = NSLock()
    private var pages: [Key: Element] = [:]
    private var pageOrder: [Key] = []
    private var fragments: [Key: Element] = [:]
    private var fragmentOrder: [Key] = []
    private var kanna: [String: any HTMLDocument] = [:]
    private var kannaOrder: [String] = []
    private var json: [String: JSONValue?] = [:]
    private var jsonOrder: [String] = []
    /// 解析次数 / 命中次数（调试与测试用）。
    public private(set) var parseCount = 0
    public private(set) var hitCount = 0

    private let maximumPages = 4
    private let maximumFragments = 64
    /// 同一次页面解析（详情 / 目录一页 / 正文 / 发现 / 搜索）里复用的 JS 上下文，作用域结束时一起释放。
    let javaScriptContexts = JavaScriptContextReuse()

    public init() {}

    /// 在一个全新的作用域里执行一段顺序的异步工作（不复用外层作用域：调用方可能在并发的子任务里）。
    public static func run<T>(_ operation: () async throws -> T) async rethrows -> T {
        try await $current.withValue(HTMLDocumentScope()) { try await operation() }
    }

    func root(_ html: String, baseURL: String, isFragment: Bool, parse: () throws -> Element) rethrows -> Element {
        let key = Key(html: html, baseURL: baseURL, isFragment: isFragment)
        let small = isFragment && html.utf16.count < 64 * 1_024
        lock.lock()
        if let element = small ? fragments[key] : pages[key] {
            hitCount += 1
            lock.unlock()
            return element
        }
        lock.unlock()
        let element = try parse()
        lock.lock()
        parseCount += 1
        if small {
            if fragments[key] == nil { fragmentOrder.append(key) }
            fragments[key] = element
            if fragmentOrder.count > maximumFragments { fragments[fragmentOrder.removeFirst()] = nil }
        } else {
            if pages[key] == nil { pageOrder.append(key) }
            pages[key] = element
            if pageOrder.count > maximumPages { pages[pageOrder.removeFirst()] = nil }
        }
        lock.unlock()
        return element
    }

    func kannaDocument(_ html: String, parse: () throws -> any HTMLDocument) rethrows -> any HTMLDocument {
        lock.lock()
        if let document = kanna[html] {
            hitCount += 1
            lock.unlock()
            return document
        }
        lock.unlock()
        let document = try parse()
        lock.lock()
        parseCount += 1
        if kanna[html] == nil { kannaOrder.append(html) }
        kanna[html] = document
        if kannaOrder.count > maximumFragments { kanna[kannaOrder.removeFirst()] = nil }
        lock.unlock()
        return document
    }

    /// 整页 JSON 解码结果（包括“不是 JSON”）在作用域内复用。JSONValue 是值类型，可安全共享。
    func decodeJSON(_ input: String) -> JSONValue? {
        lock.lock()
        if let cached = json[input] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let value = try? JSONValue.decode(data: Data(input.utf8))
        lock.lock()
        if json[input] == nil { jsonOrder.append(input) }
        json[input] = .some(value)
        if jsonOrder.count > maximumPages { json[jsonOrder.removeFirst()] = nil }
        lock.unlock()
        return value
    }
}

public struct HTMLRuleEvaluator: Sendable {
    private enum IndexItem {
        case index(Int)
        case range(Int?, Int?, Int)
    }

    private struct IndexedSelector {
        var selector: String
        var excludes: Bool
        var items: [IndexItem]
    }

    public init() {}

    public func selectCSSFragments(_ rule: String, html: String, baseURL: String = "", isFragment: Bool = false) throws -> [String] {
        do {
            let root = try parseRoot(html, baseURL: baseURL, isFragment: isFragment)
            let stages = splitChain(rule).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return try selectElements(stages: stages, from: root).map { try $0.outerHtml() }
        } catch {
            throw RuleEngineError.malformedRule(rule: rule, detail: cssFailureDetail(error))
        }
    }

    public func extractCSS(_ rule: String, html: String, baseURL: String = "", isFragment: Bool = false) throws -> [String] {
        do {
            let parsed = try parseCSSExtraction(rule)
            // `@html` 会删除 script/style（修改 DOM），必须用一份新解析的文档，不能动缓存里的那份。
            let root = parsed.output == "html"
                ? try parseRootUncached(html, baseURL: baseURL, isFragment: isFragment)
                : try parseRoot(html, baseURL: baseURL, isFragment: isFragment)
            let elements = try selectElements(stages: parsed.selectors, from: root)
            if parsed.output == "html" {
                for element in elements {
                    try element.select("script").remove()
                    try element.select("style").remove()
                }
                let value = try elements.map { try $0.outerHtml() }.joined(separator: "\n")
                return value.isEmpty ? [] : [value]
            }
            if parsed.output == "all" {
                let value = try elements.map { try $0.outerHtml() }.joined(separator: "\n")
                return value.isEmpty ? [] : [value]
            }
            var seenAttributes: Set<String> = []
            return try elements.compactMap { element in
                let value: String
                switch parsed.output {
                case "text": value = try element.text()
                case "ownText": value = element.ownText()
                case "textNodes":
                    value = element.textNodes().map { $0.text().trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                default:
                    value = try element.attr(parsed.output)
                    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          seenAttributes.insert(value).inserted else { return nil }
                }
                return value.isEmpty ? nil : value
            }
        } catch let error as RuleEngineError {
            throw error
        } catch {
            throw RuleEngineError.malformedRule(rule: rule, detail: cssFailureDetail(error))
        }
    }

    public func selectXPathFragments(_ rule: String, html: String, isFragment: Bool = false) throws -> [String] {
        try xpathResult(rule, html: html, isFragment: isFragment).compactMap(\.toHTML)
    }

    public func extractXPath(_ rule: String, html: String, isFragment: Bool = false) throws -> [String] {
        let result = try xpathResult(rule, html: html, isFragment: isFragment)
        switch result {
        case .none:
            return []
        case .NodeSet:
            return result.compactMap { node in
                let value = node.text ?? node.content ?? ""
                return value.isEmpty ? nil : value
            }
        case .Bool(let value):
            return [String(value)]
        case .Number(let value):
            return [value.rounded() == value ? String(format: "%.0f", value) : String(value)]
        case .String(let value):
            return value.isEmpty ? [] : [value]
        }
    }

    private func xpathResult(_ rule: String, html: String, isFragment: Bool) throws -> XPathObject {
        let document = try parseKanna(html, rule: rule)
        if isFragment, let element = document.at_xpath("/html/body/*[1]") {
            return element.xpath(rule)
        }
        return document.xpath(rule)
    }

    private func parseKanna(_ html: String, rule: String) throws -> any HTMLDocument {
        do {
            if let scope = HTMLDocumentScope.current {
                return try scope.kannaDocument(html) { try Kanna.HTML(html: html, encoding: .utf8) }
            }
            return try Kanna.HTML(html: html, encoding: .utf8)
        } catch {
            throw RuleEngineError.malformedRule(rule: rule, detail: "HTML 解析失败：\(error.localizedDescription)")
        }
    }

    private func parseCSSExtraction(_ rule: String) throws -> (selectors: [String], output: String) {
        let components = splitChain(rule)
        guard components.count > 1 else {
            let selector = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selector.isEmpty else {
                throw RuleEngineError.malformedRule(rule: rule, detail: "CSS selector 不能为空")
            }
            if selector.range(of: #"^[\w:-]+$"#, options: .regularExpression) != nil {
                return ([], selector)
            }
            return ([selector], "text")
        }
        var selectors = components.dropLast().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let output = components.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        while selectors.first?.isEmpty == true { selectors.removeFirst() }
        guard selectors.allSatisfy({ !$0.isEmpty }), !output.isEmpty else {
            throw RuleEngineError.malformedRule(rule: rule, detail: "CSS 取值规则必须是 selector@text 或 selector@attribute")
        }
        return (selectors, output)
    }

    private func cssFailureDetail(_ error: Error) -> String {
        if case SwiftSoup.Exception.Error(_, let message) = error {
            return "CSS 规则执行失败：\(message)"
        }
        return "CSS 规则执行失败：\(error.localizedDescription)"
    }

    private func splitChain(_ rule: String) -> [String] {
        var parts: [String] = []
        var quote: Character?
        var escaped = false
        var squareDepth = 0
        var roundDepth = 0
        var start = rule.startIndex
        for index in rule.indices {
            let character = rule[index]
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let activeQuote = quote {
                if character == activeQuote { quote = nil }
                continue
            }
            if character == "\"" || character == "'" { quote = character; continue }
            if character == "[" { squareDepth += 1 }
            if character == "]" { squareDepth -= 1 }
            if character == "(" { roundDepth += 1 }
            if character == ")" { roundDepth -= 1 }
            if character == "@", squareDepth == 0, roundDepth == 0 {
                parts.append(String(rule[start..<index]))
                start = rule.index(after: index)
            }
        }
        parts.append(String(rule[start...]))
        return parts
    }

    private func parseRoot(_ html: String, baseURL: String, isFragment: Bool) throws -> Element {
        if let scope = HTMLDocumentScope.current {
            return try scope.root(html, baseURL: baseURL, isFragment: isFragment) {
                try parseRootUncached(html, baseURL: baseURL, isFragment: isFragment)
            }
        }
        return try parseRootUncached(html, baseURL: baseURL, isFragment: isFragment)
    }

    private func parseRootUncached(_ html: String, baseURL: String, isFragment: Bool) throws -> Element {
        guard isFragment else { return try SwiftSoup.parse(html, baseURL) }
        if html.range(of: #"^\s*(?:<!doctype\b|<html\b)"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return try SwiftSoup.parse(html, baseURL)
        }
        // Reconstruct the selected element, not a new document. In particular,
        // parsing a standalone tr/td as a document discards its table structure.
        let tag = html.range(of: #"^\s*<([A-Za-z][A-Za-z0-9:-]*)"#, options: .regularExpression)
            .map { String(html[$0]).trimmingCharacters(in: .whitespacesAndNewlines).dropFirst().lowercased() } ?? ""
        let parent: String
        switch tag {
        case "tr": parent = "tbody"
        case "td", "th": parent = "tr"
        case "tbody", "thead", "tfoot", "caption", "colgroup": parent = "table"
        case "col": parent = "colgroup"
        case "option", "optgroup": parent = "select"
        default: parent = "body"
        }
        let container = try Element(Tag.valueOf(parent), baseURL)
        let nodes = try Parser.parseFragment(html, container, Array(baseURL.utf8))
        let elements = nodes.compactMap { $0 as? Element }
        if elements.count == 1, let element = elements.first { return element }
        return try SwiftSoup.parseBodyFragment(html, baseURL)
    }

    private func selectElements(stages: [String], from document: Element) throws -> [Element] {
        var current: [Element] = [document]
        for stage in stages {
            var selected: [Element] = []
            let parsed = parseIndexedSelector(stage)
            for parent in current {
                let candidates: [Element]
                switch parsed.selector {
                case "", "children": candidates = parent.children().array()
                default: candidates = try parent.select(cssSelector(parsed.selector)).array()
                }
                selected += applyIndex(parsed, to: candidates)
            }
            current = selected
        }
        return current
    }

    private func cssSelector(_ legacy: String) -> String {
        if legacy.hasPrefix("class.") { return "." + legacy.dropFirst(6) }
        if legacy.hasPrefix("tag.") { return String(legacy.dropFirst(4)) }
        if legacy.hasPrefix("id.") { return "#" + legacy.dropFirst(3) }
        if legacy.hasPrefix("text.") {
            let value = String(legacy.dropFirst(5)).replacingOccurrences(of: "\"", with: "\\\"")
            return ":containsOwn(\(value))"
        }
        return legacy
    }

    private func parseIndexedSelector(_ source: String) -> IndexedSelector {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasSuffix("]"), let open = value.lastIndex(of: "[") {
            var content = String(value[value.index(after: open)..<value.index(before: value.endIndex)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let allowed = CharacterSet(charactersIn: "!-0123456789:, ")
            if !content.isEmpty, content.unicodeScalars.allSatisfy(allowed.contains) {
                let excludes = content.hasPrefix("!")
                if excludes { content.removeFirst() }
                let items = content.split(separator: ",", omittingEmptySubsequences: false).compactMap(parseIndexItem)
                if !items.isEmpty {
                    return .init(
                        selector: String(value[..<open]).trimmingCharacters(in: .whitespacesAndNewlines),
                        excludes: excludes,
                        items: items
                    )
                }
            }
        }

        for delimiter in ["!", "."] {
            guard let marker = value.lastIndex(of: Character(delimiter)) else { continue }
            let suffix = String(value[value.index(after: marker)...])
            let values = suffix.split(separator: ":", omittingEmptySubsequences: false).compactMap {
                Int($0.trimmingCharacters(in: .whitespaces))
            }
            if !suffix.isEmpty, values.count == suffix.split(separator: ":", omittingEmptySubsequences: false).count {
                return .init(
                    selector: String(value[..<marker]),
                    excludes: delimiter == "!",
                    items: values.map(IndexItem.index)
                )
            }
        }
        return .init(selector: value, excludes: false, items: [])
    }

    private func parseIndexItem(_ source: Substring) -> IndexItem? {
        let values = source.split(separator: ":", omittingEmptySubsequences: false)
        if values.count == 1, let index = Int(values[0].trimmingCharacters(in: .whitespaces)) {
            return .index(index)
        }
        guard (2...3).contains(values.count) else { return nil }
        let start = values[0].isEmpty ? nil : Int(values[0].trimmingCharacters(in: .whitespaces))
        let end = values[1].isEmpty ? nil : Int(values[1].trimmingCharacters(in: .whitespaces))
        let step = values.count == 3 ? Int(values[2].trimmingCharacters(in: .whitespaces)) ?? 1 : 1
        return step == 0 ? nil : .range(start, end, step)
    }

    private func applyIndex(_ selector: IndexedSelector, to elements: [Element]) -> [Element] {
        guard !selector.items.isEmpty, !elements.isEmpty else { return elements }
        var indexes: [Int] = []
        func append(_ index: Int) {
            let resolved = index < 0 ? elements.count + index : index
            if elements.indices.contains(resolved), !indexes.contains(resolved) { indexes.append(resolved) }
        }
        for item in selector.items {
            switch item {
            case .index(let index): append(index)
            case .range(let rawStart, let rawEnd, let rawStep):
                var start = rawStart ?? 0
                var end = rawEnd ?? (elements.count - 1)
                if start < 0 { start += elements.count }
                if end < 0 { end += elements.count }
                if (start < 0 && end < 0) || (start >= elements.count && end >= elements.count) {
                    continue
                }
                start = min(max(start, 0), elements.count - 1)
                end = min(max(end, 0), elements.count - 1)
                let direction = end >= start ? 1 : -1
                let normalizedStep: Int
                if rawStep > 0 {
                    normalizedStep = rawStep
                } else if -rawStep < elements.count {
                    normalizedStep = rawStep + elements.count
                } else {
                    normalizedStep = 1
                }
                let step = max(normalizedStep, 1) * direction
                var cursor = start
                while direction > 0 ? cursor <= end : cursor >= end {
                    append(cursor)
                    cursor += step
                }
            }
        }
        if selector.excludes {
            let excluded = Set(indexes)
            return elements.enumerated().compactMap { excluded.contains($0.offset) ? nil : $0.element }
        }
        return indexes.map { elements[$0] }
    }
}

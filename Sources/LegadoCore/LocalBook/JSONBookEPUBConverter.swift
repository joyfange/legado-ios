// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Core/EPUB/BookParsing.swift (`JSONBookParser`: title / author keys, where the chapter list is found,
// how one chapter's title and body are read); adapted for 墨卷 (Legado iOS): the book is written as an EPUB with
// one chapter per JSON chapter (same pipeline as Markdown / HTML), and a JSON is only taken as a book when it has
// chapter text and none of the keys of 墨卷's book sources, subscriptions, rules or read-aloud engines.
// See THIRD_PARTY_NOTICES.md.

import Foundation

/// JSON 电子书（爬下来的小说常见的格式）：`{"title": …, "author": …, "chapters": [{"title": …, "content": …}]}`，
/// 或者直接是章节数组。导入时转成 EPUB，之后和 EPUB 一样读。
///
/// 书源、订阅源、替换规则、朗读引擎、目录规则这些 JSON 不算书：看到它们的字段就不当书导入（交给原来的导入）。
public enum JSONBookEPUBConverter {
    public struct Chapter: Equatable, Sendable {
        public var title: String
        public var body: String
    }

    public struct Document: Equatable, Sendable {
        public var title: String
        public var author: String
        public var chapters: [Chapter]
    }

    public enum ConversionError: Error, LocalizedError, Sendable {
        case notABook

        public var errorDescription: String? {
            switch self {
            case .notABook: "这个 JSON 文件里没有可读的章节正文"
            }
        }
    }

    /// 太大的 JSON 不当书读（整个文件要读进内存解析）。
    static let sizeLimit = 64 * 1_024 * 1_024

    /// 墨卷自己的配置 JSON 的字段：有这些字段就不是书。
    static let configurationKeys: Set<String> = [
        "booksourceurl", "booksourcename", "booksourcetype", "rulesearch", "rulecontent", "ruletoc", "rulebookinfo",
        "sourceurl", "sourcename", "rulearticles", "pattern", "replacement", "isregex", "scope",
        "contenttype", "loginurl", "concurrentrate", "rule", "example", "urlrule", "showrule",
        // 书源 / 订阅源的订阅清单（`{"sourceUrls": [链接…]}`，书源导入会挨个下载），导出的书签（带摘录 `bookText`）。
        "sourceurls", "booktext"
    ]

    // MARK: 识别

    /// 文件是不是 JSON 电子书（`.json`，或者内容以 `{` / `[` 开头）。
    public static func isBook(_ url: URL) -> Bool {
        guard url.isFileURL,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size <= sizeLimit,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return document(from: data, fallbackTitle: "") != nil
    }

    /// 解析成书；不是书时为 nil。
    public static func document(from data: Data, fallbackTitle: String) -> Document? {
        guard let first = data.first(where: { ![9, 10, 13, 32, 0xEF, 0xBB, 0xBF].contains($0) }), first == 0x7B || first == 0x5B,
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              !looksLikeConfiguration(root) else { return nil }
        var chapters = extractChapters(from: root).filter { !$0.body.isEmpty || !$0.title.isEmpty }
        // 只有一串链接（订阅清单、书单链接）不是书：书源导入能认 `["https://…/a.json", …]` 这种清单。
        if isLinkList(chapters) { return nil }
        // 至少有一章有正文：只有标题的列表（目录、书单）不是书。
        if !chapters.contains(where: { !$0.body.isEmpty }) {
            // 整本只有一段正文：{"title": …, "content": …}。
            guard let dictionary = root as? [String: Any],
                  let content = firstString(in: dictionary, keys: ["content", "text", "body"]), !content.isEmpty else { return nil }
            chapters = [Chapter(title: "", body: content)]
        }
        let title = firstStringDeep(in: root, keys: ["title", "bookTitle", "bookName", "name"], depth: 1) ?? fallbackTitle
        let author = firstStringDeep(in: root, keys: ["author", "writer", "creator"], depth: 1) ?? ""
        return Document(title: title, author: author, chapters: chapters)
    }

    /// 根对象（或数组里的前几项）带着书源、订阅、规则等的字段。
    static func looksLikeConfiguration(_ root: Any) -> Bool {
        func hasConfigurationKey(_ value: Any) -> Bool {
            guard let dictionary = value as? [String: Any] else { return false }
            return dictionary.keys.contains { configurationKeys.contains($0.lowercased()) }
        }
        if hasConfigurationKey(root) { return true }
        if let array = root as? [Any] { return array.prefix(5).contains(where: hasConfigurationKey) }
        return false
    }

    /// 每一章都只有正文、正文就是一个链接（没有空白的 http / https 地址）。
    static func isLinkList(_ chapters: [Chapter]) -> Bool {
        let bodies = chapters.filter { !$0.body.isEmpty }
        guard !bodies.isEmpty, chapters.allSatisfy({ $0.title.isEmpty }) else { return false }
        return bodies.allSatisfy { chapter in
            let lower = chapter.body.lowercased()
            return (lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("legado://"))
                && !chapter.body.contains(where: { $0.isWhitespace })
        }
    }

    // MARK: 转换

    public static func convert(source: URL, to destination: URL, fallbackTitle: String) throws {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard data.count <= sizeLimit, let document = document(from: data, fallbackTitle: fallbackTitle) else {
            throw ConversionError.notABook
        }
        let escape = MOBIMarkupNormalizer.escaped
        let bookTitle = document.title.isEmpty ? fallbackTitle : document.title
        let chapters = document.chapters.enumerated().map { index, chapter -> MarkdownEPUBConverter.Chapter in
            let title = chapter.title.isEmpty ? (document.chapters.count == 1 ? bookTitle : "第 \(index + 1) 章") : chapter.title
            var html = "<h2>\(escape(title))</h2>\n"
            for line in chapter.body.components(separatedBy: .newlines) {
                let text = line.trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { html += "<p>\(escape(text))</p>\n" }
            }
            return MarkdownEPUBConverter.Chapter(title: title, level: 1, html: html)
        }
        try MarkdownEPUBConverter.write(chapters: chapters, images: [], title: bookTitle,
                                        author: document.author.isEmpty ? nil : document.author, language: nil,
                                        identifier: "urn:sha256:" + EPUBPackageArchive.sha256(data), to: destination)
    }

    // MARK: Yuedu JSONBookParser

    static func extractChapters(from value: Any) -> [Chapter] {
        if let array = value as? [Any], looksLikeChapterArray(array) {
            return array.compactMap(chapter(from:))
        }
        guard let dictionary = value as? [String: Any] else { return [] }
        let preferredKeys = ["chapters", "chapterList", "chapter_list", "toc", "list", "items", "data"]
        for key in preferredKeys {
            guard let candidate = Self.value(for: key, in: dictionary) else { continue }
            if let array = candidate as? [Any], looksLikeChapterArray(array) {
                return array.compactMap(chapter(from:))
            }
            let nested = extractChapters(from: candidate)
            if !nested.isEmpty { return nested }
        }
        for key in dictionary.keys.sorted() {
            guard let candidate = dictionary[key] else { continue }
            let nested = extractChapters(from: candidate)
            if !nested.isEmpty { return nested }
        }
        return []
    }

    private static func looksLikeChapterArray(_ array: [Any]) -> Bool {
        guard !array.isEmpty else { return false }
        return array.contains { item in
            if item is String { return true }
            guard let dictionary = item as? [String: Any] else { return false }
            return firstString(in: dictionary, keys: ["title", "name", "chapterTitle", "chapterName", "content", "text", "body"]) != nil
                || Self.value(for: "paragraphs", in: dictionary) != nil
        }
    }

    private static func chapter(from value: Any) -> Chapter? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : Chapter(title: "", body: trimmed)
        }
        guard let dictionary = value as? [String: Any] else { return nil }
        let title = firstString(in: dictionary, keys: ["title", "name", "chapterTitle", "chapterName"]) ?? ""
        let body = firstContentString(in: dictionary).trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty, body.isEmpty { return nil }
        return Chapter(title: title, body: body)
    }

    private static func firstContentString(in dictionary: [String: Any]) -> String {
        for key in ["content", "text", "body", "paragraph", "paragraphs", "value"] {
            guard let candidate = Self.value(for: key, in: dictionary) else { continue }
            if let string = candidate as? String { return string }
            if let strings = candidate as? [String] { return strings.joined(separator: "\n") }
            if let array = candidate as? [Any] {
                let joined = array.compactMap { item -> String? in
                    if let string = item as? String { return string }
                    if let number = item as? NSNumber { return number.stringValue }
                    return nil
                }.filter { !$0.isEmpty }.joined(separator: "\n")
                if !joined.isEmpty { return joined }
            }
        }
        return ""
    }

    /// 书名、作者只在根对象和下一层里找（深处的 name 多半是别的东西，比如章节名）。
    private static func firstStringDeep(in value: Any, keys: [String], depth: Int) -> String? {
        guard let dictionary = value as? [String: Any] else { return nil }
        if let direct = firstString(in: dictionary, keys: keys) { return direct }
        guard depth > 0 else { return nil }
        for key in dictionary.keys.sorted() {
            guard let nested = dictionary[key], nested is [String: Any] else { continue }
            if let found = firstStringDeep(in: nested, keys: keys, depth: depth - 1) { return found }
        }
        return nil
    }

    private static func firstString(in dictionary: [String: Any], keys: [String]) -> String? {
        for key in keys {
            guard let candidate = Self.value(for: key, in: dictionary) else { continue }
            if let string = candidate as? String {
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let number = candidate as? NSNumber { return number.stringValue }
        }
        return nil
    }

    private static func value(for key: String, in dictionary: [String: Any]) -> Any? {
        if let direct = dictionary[key] { return direct }
        let lower = key.lowercased()
        return dictionary.first { $0.key.lowercased() == lower }?.value
    }
}

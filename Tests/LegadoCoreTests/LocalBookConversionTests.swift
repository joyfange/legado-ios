import Foundation
import Testing
@testable import LegadoCore

struct LocalBookConversionTests {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func markdownBecomesEPUBWithHeadingChapters() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("笔记.md")
        try """
            ---
            title: "测试文档"
            author: 作者甲
            ---
            开头的话，**加粗** 和 *强调*。

            # 第一章

            第一段 `code` 与 [链接](https://example.com)。

            - 一
            - 二
              1. 嵌套

            ## 第一节

            > 引用

            ```
            let x = 1 < 2
            ```

            ![远程图](https://example.com/a.png)

            # 第二章

            | 列 | 值 |
            |---|--:|
            | a | 1 |
            """.write(to: source, atomically: true, encoding: .utf8)

        let library = directory.appendingPathComponent("Library", isDirectory: true)
        let stored = try LocalBookService().importFile(at: source, into: library)
        #expect(stored.book.name == "测试文档")
        #expect(stored.book.author == "作者甲")
        #expect(URL(string: stored.book.bookUrl)?.pathExtension == "epub")
        let titles = stored.chapters.map(\.title)
        #expect(titles.contains("第一章") && titles.contains("第一节") && titles.contains("第二章"))
        let first = try #require(stored.chapters.first { $0.title == "第一章" })
        let content = try LocalBookService().loadContent(book: stored.book, chapter: first)
        #expect(content.content.contains("第一段"))
    }

    @Test func markdownWithoutFrontMatterKeepsFileName() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("随笔.markdown")
        try "只有一段文字。\n".write(to: source, atomically: true, encoding: .utf8)
        let target = directory.appendingPathComponent("out.epub")
        try LocalBookConversion.convertToEPUB(source: source, destination: target, fallbackTitle: "随笔")
        let report = try LocalBookService().openFile(at: target)
        #expect(report.book.name == "随笔")
        #expect(!report.chapters.isEmpty)
    }

    @Test func refusesNonMOBIAndEncryptedFiles() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("坏文件.azw3")
        try Data(repeating: 0, count: 200).write(to: source)
        let target = directory.appendingPathComponent("out.epub")
        #expect(throws: MOBIError.notMOBI) {
            try LocalBookConversion.convertToEPUB(source: source, destination: target, fallbackTitle: "坏文件")
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(MOBIError.encrypted(2).localizedDescription.contains("DRM"))
    }

    @Test func sniffsMOBIHeader() {
        var header = Data(repeating: 0, count: 80)
        header.replaceSubrange(60..<68, with: Data("BOOKMOBI".utf8))
        #expect(LocalBookConversion.isMOBI(header: header))
        #expect(!LocalBookConversion.isMOBI(header: Data(repeating: 0, count: 80)))
    }
}

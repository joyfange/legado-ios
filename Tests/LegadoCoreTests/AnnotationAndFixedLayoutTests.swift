import CoreGraphics
import Foundation
import SQLite3
import Testing
import ZIPFoundation
@testable import LegadoCore

/// 正文标注（高亮 / 底线 / 笔记）的持久化与重新定位、固定版式 EPUB 的识别、书里声明的排版方向。
struct AnnotationAndFixedLayoutTests {
    // MARK: - 标注重新定位

    @Test func annotationAnchorUsesHintWhenTextUnchanged() {
        let text = "第一段文字。重点在这里。第二段文字。"
        let range = (text as NSString).range(of: "重点在这里")
        let context = BookAnnotationAnchor.context(of: range, in: text)
        #expect(context.prefix == "第一段文字。")
        #expect(context.suffix == "。第二段文字。")
        let annotation = BookAnnotation(bookUrl: "file:///a.epub", chapterHref: "a.xhtml", spineIndex: 0,
                                        start: range.location, length: range.length, text: "重点在这里",
                                        prefix: context.prefix, suffix: context.suffix)
        let located = BookAnnotationAnchor.locate(annotation, in: text)
        #expect(located == range)
    }

    @Test func annotationAnchorFollowsTextThatMoved() {
        // 换了替换规则：前面多了几个字，原偏移已经不对，按原句找回来。
        let original = "开头。重点在这里。结尾。"
        let range = (original as NSString).range(of: "重点在这里")
        let context = BookAnnotationAnchor.context(of: range, in: original)
        let annotation = BookAnnotation(bookUrl: "b", chapterHref: "a.xhtml", spineIndex: 0,
                                        start: range.location, length: range.length, text: "重点在这里",
                                        prefix: context.prefix, suffix: context.suffix)
        let changed = "新加的一句话。开头。重点在这里。结尾。"
        let located = BookAnnotationAnchor.locate(annotation, in: changed)
        #expect(located == (changed as NSString).range(of: "重点在这里"))
    }

    @Test func annotationAnchorPicksOccurrenceByContext() {
        // 同一句话出现两次：按前后文挑标注的那一处，而不是离旧偏移最近的那处。
        let text = "甲说：好的。乙说：好的。"
        let ns = text as NSString
        let second = ns.range(of: "好的", options: .backwards)
        let context = BookAnnotationAnchor.context(of: second, in: text)
        let annotation = BookAnnotation(bookUrl: "c", chapterHref: "a.xhtml", spineIndex: 0,
                                        start: 0, length: second.length, text: "好的",
                                        prefix: context.prefix, suffix: context.suffix)
        let located = BookAnnotationAnchor.locate(annotation, in: text, hint: 0)
        #expect(located == second)
    }

    @Test func annotationAnchorReturnsNilWhenQuoteIsGone() {
        let annotation = BookAnnotation(bookUrl: "d", chapterHref: "a.xhtml", spineIndex: 0,
                                        start: 3, length: 2, text: "不见了")
        let located = BookAnnotationAnchor.locate(annotation, in: "这一章里没有那句话。")
        #expect(located == nil)
    }

    @Test func annotationNoteTrimsBlankNotes() {
        var annotation = BookAnnotation(bookUrl: "e", chapterHref: "a.xhtml", spineIndex: 0, start: 0, length: 1, text: "字")
        annotation.note = "   \n"
        #expect(annotation.trimmedNote == nil)
        annotation.note = " 想法 "
        #expect(annotation.trimmedNote == "想法")
    }

    @Test func annotationsSortBySpineThenOffset() {
        let a = BookAnnotation(id: "a", bookUrl: "f", chapterHref: "2.xhtml", spineIndex: 2, start: 0, length: 1, text: "甲")
        let b = BookAnnotation(id: "b", bookUrl: "f", chapterHref: "1.xhtml", spineIndex: 1, start: 9, length: 1, text: "乙")
        let c = BookAnnotation(id: "c", bookUrl: "f", chapterHref: "1.xhtml", spineIndex: 1, start: 2, length: 1, text: "丙")
        let ids = BookAnnotation.sorted([a, b, c]).map(\.id)
        #expect(ids == ["c", "b", "a"])
    }

    // MARK: - 标注持久化

    @Test func annotationsPersistPerBookAndDelete() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("legado.sqlite3")
        let database = try LegadoDatabase(url: url)
        var first = BookAnnotation(id: "1", bookUrl: "file:///one.epub", bookName: "一", chapterHref: "OEBPS/a.xhtml",
                                   spineIndex: 1, chapterIndex: 3, chapterName: "第三章", start: 10, length: 4,
                                   baseStart: 12, baseEnd: 16, text: "重点文字", prefix: "前", suffix: "后",
                                   style: .highlight, color: .green, createdAt: 100)
        let second = BookAnnotation(id: "2", bookUrl: "file:///one.epub", chapterHref: "OEBPS/b.xhtml", spineIndex: 2,
                                    start: 0, length: 2, text: "底线", style: .underline, color: .blue, createdAt: 200)
        let other = BookAnnotation(id: "3", bookUrl: "file:///two.epub", chapterHref: "x.xhtml", spineIndex: 0,
                                   start: 0, length: 1, text: "别", createdAt: 50)
        try await database.saveAnnotation(first)
        try await database.saveAnnotation(second)
        try await database.saveAnnotation(other)

        let loaded = try await database.loadAnnotations(bookURL: "file:///one.epub")
        #expect(loaded == [first, second])

        // 改笔记：同一个 id 覆盖，不多出一条。
        first.note = "我的笔记"
        first.color = .pink
        try await database.saveAnnotation(first)
        let updated = try await database.loadAnnotations(bookURL: "file:///one.epub")
        #expect(updated.count == 2)
        #expect(updated.first?.note == "我的笔记")
        #expect(updated.first?.color == .pink)

        try await database.deleteAnnotations(ids: ["1"])
        let afterDelete = try await database.loadAnnotations(bookURL: "file:///one.epub")
        #expect(afterDelete == [second])
        try await database.deleteAnnotations(bookURL: "file:///one.epub")
        let emptied = try await database.loadAnnotations(bookURL: "file:///one.epub")
        #expect(emptied.isEmpty)
        let untouched = try await database.loadAnnotations(bookURL: "file:///two.epub")
        #expect(untouched == [other])

        // 重新打开数据库还在。
        let reopened = try LegadoDatabase(url: url)
        let persisted = try await reopened.loadAnnotations(bookURL: "file:///two.epub")
        #expect(persisted == [other])
    }

    @Test func migrationFromVersion9AddsAnnotationsTable() async throws {
        #expect(LegadoDatabase.schemaVersion == 10)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("legado.sqlite3")
        _ = try LegadoDatabase(url: url)
        // 改回第 9 版：没有标注表。
        var handle: OpaquePointer?
        let opened = sqlite3_open(url.path, &handle)
        #expect(opened == SQLITE_OK)
        let downgrade = "DROP INDEX IF EXISTS annotations_book_url; DROP TABLE IF EXISTS annotations; PRAGMA user_version = 9;"
        let executed = sqlite3_exec(handle, downgrade, nil, nil, nil)
        #expect(executed == SQLITE_OK)
        sqlite3_close(handle)

        let database = try LegadoDatabase(url: url)
        let annotation = BookAnnotation(id: "m", bookUrl: "file:///m.epub", chapterHref: "a.xhtml", spineIndex: 0,
                                        start: 0, length: 1, text: "迁")
        try await database.saveAnnotation(annotation)
        let loaded = try await database.loadAnnotations(bookURL: "file:///m.epub")
        #expect(loaded == [annotation])

        var check: OpaquePointer?
        _ = sqlite3_open(url.path, &check)
        defer { sqlite3_close(check) }
        var statement: OpaquePointer?
        _ = sqlite3_prepare_v2(check, "PRAGMA user_version", -1, &statement, nil)
        let stepped = sqlite3_step(statement)
        #expect(stepped == SQLITE_ROW)
        let version = sqlite3_column_int(statement, 0)
        sqlite3_finalize(statement)
        #expect(version == 10)
    }

    @Test func annotationDecodesWithAllFields() throws {
        let annotation = BookAnnotation(id: "x", bookUrl: "u", chapterHref: "h", spineIndex: 1, start: 2, length: 3,
                                        text: "abc", style: .underline, color: .orange, note: "n", createdAt: 5)
        let data = try JSONEncoder().encode(annotation)
        let decoded = try JSONDecoder().decode(BookAnnotation.self, from: data)
        #expect(decoded == annotation)
        #expect(decoded.updatedAt == 5)
    }

    // MARK: - 固定版式识别

    @Test func renditionLayoutParsing() {
        let global = EPUBRenditionParser.globalFixedLayout(metas: [
            (property: "rendition:layout", name: nil, content: nil, text: " pre-paginated ")
        ])
        #expect(global)
        let reflowable = EPUBRenditionParser.globalFixedLayout(metas: [
            (property: "rendition:layout", name: nil, content: nil, text: "reflowable")
        ])
        #expect(!reflowable)
        let kindle = EPUBRenditionParser.globalFixedLayout(metas: [
            (property: nil, name: "fixed-layout", content: "true", text: "")
        ])
        #expect(kindle)
        let none = EPUBRenditionParser.globalFixedLayout(metas: [])
        #expect(!none)
        // itemref 上的 properties 覆盖全书设置。
        let itemFixed = EPUBRenditionParser.isPrePaginated(global: false, itemProperties: ["rendition:layout-pre-paginated"])
        #expect(itemFixed)
        let itemReflow = EPUBRenditionParser.isPrePaginated(global: true, itemProperties: ["page-spread-left", "rendition:layout-reflowable"])
        #expect(!itemReflow)
        let inherits = EPUBRenditionParser.isPrePaginated(global: true, itemProperties: ["page-spread-right"])
        #expect(inherits)
    }

    @Test func viewportSizesParse() {
        #expect(EPUBRenditionParser.viewportSize("width=1072, height=1448") == CGSize(width: 1072, height: 1448))
        #expect(EPUBRenditionParser.viewportSize("height = 800 , width = 600") == CGSize(width: 600, height: 800))
        #expect(EPUBRenditionParser.viewportSize("1200x1600") == CGSize(width: 1200, height: 1600))
        #expect(EPUBRenditionParser.viewportSize("width=device-width") == nil)
        let html = #"<html><head><meta name="viewport" content="width=600, height=900"/></head><body/></html>"#
        #expect(EPUBRenditionParser.pageSize(html: html) == CGSize(width: 600, height: 900))
        let svg = #"<html><body><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1280 1810"><image/></svg></body></html>"#
        #expect(EPUBRenditionParser.pageSize(html: svg) == CGSize(width: 1280, height: 1810))
        #expect(EPUBRenditionParser.pageSize(html: "<html><body><p>x</p></body></html>") == nil)
    }

    @Test func fittingViewportReplacesBookViewport() {
        let html = #"<html xmlns="http://www.w3.org/1999/xhtml"><head><meta name="viewport" content="width=600, height=900"/><title>p</title></head><body/></html>"#
        let fitted = EPUBRenditionParser.fittingViewport(html: html, page: CGSize(width: 600, height: 900),
                                                         fit: CGSize(width: 300, height: 450))
        #expect(fitted.contains("initial-scale=0.5000"))
        #expect(fitted.contains("width=600, height=900"))
        let count = fitted.components(separatedBy: "name=\"viewport\"").count - 1
        #expect(count == 1)
        let noHead = EPUBRenditionParser.fittingViewport(html: "<html><body/></html>", page: CGSize(width: 100, height: 100),
                                                         fit: CGSize(width: 200, height: 300))
        #expect(noHead.contains("<head><meta name=\"viewport\""))
        #expect(noHead.contains("initial-scale=2.0000"))
    }

    @Test func fixedLayoutPublicationIsDetected() throws {
        let opfMeta = #"<meta property="rendition:layout">pre-paginated</meta><meta property="rendition:spread">none</meta>"#
        let url = try makeEPUB(meta: opfMeta, spineAttributes: #" page-progression-direction="rtl""#,
                               itemProperties: ["", "rendition:layout-reflowable"],
                               pageHead: #"<meta name="viewport" content="width=800, height=1200"/>"#)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let publication = try EPUBPublication(url: url)
        #expect(publication.metadata.fixedLayout)
        #expect(publication.isFixedLayout)
        let flags = publication.spine.map(\.prePaginated)
        #expect(flags == [true, false])
        #expect(publication.fixedPageSize(spine: 0) == CGSize(width: 800, height: 1200))
        let direction = publication.declaredDirection()
        #expect(direction.rightToLeft)
        #expect(!direction.vertical)
    }

    @Test func reflowableBookWithFixedCoverStaysReflowable() throws {
        let url = try makeEPUB(meta: "", spineAttributes: "", itemProperties: ["rendition:layout-pre-paginated", ""], pageHead: "")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let publication = try EPUBPublication(url: url)
        #expect(!publication.metadata.fixedLayout)
        let flags = publication.spine.map(\.prePaginated)
        #expect(flags == [true, false])
        #expect(!publication.isFixedLayout)
        let direction = publication.declaredDirection()
        #expect(direction == EPUBDeclaredDirection(vertical: false, rightToLeft: false))
    }

    // MARK: - 排版方向

    @Test func verticalWritingDetection() {
        let rootRule = EPUBRenditionParser.declaresVerticalWriting(
            primaryWritingMode: "", styleSheets: ["@charset \"utf-8\";\nhtml { -epub-writing-mode: vertical-rl; writing-mode: vertical-rl; }"],
            documents: []
        )
        #expect(rootRule)
        // class 写在 html 标签上（日文书常见的 .vrtl）。
        let classRule = EPUBRenditionParser.declaresVerticalWriting(
            primaryWritingMode: "", styleSheets: [".vrtl { -webkit-writing-mode: vertical-rl; }"],
            documents: [#"<html xmlns="http://www.w3.org/1999/xhtml" class="vrtl" xml:lang="ja"><head/><body class="p-text">"#]
        )
        #expect(classRule)
        // 只有某个 class 竖排、根元素上没用到：不算整本竖排。
        let unused = EPUBRenditionParser.declaresVerticalWriting(
            primaryWritingMode: "", styleSheets: [".tate { writing-mode: vertical-rl; } p { text-indent: 2em; }"],
            documents: [#"<html><head/><body class="main"><p class="tate">竖</p></body></html>"#]
        )
        #expect(!unused)
        let inline = EPUBRenditionParser.declaresVerticalWriting(
            primaryWritingMode: "", styleSheets: [],
            documents: [#"<html><head/><body style="writing-mode: vertical-rl">"#]
        )
        #expect(inline)
        let kindle = EPUBRenditionParser.declaresVerticalWriting(primaryWritingMode: "vertical-rl", styleSheets: [], documents: [])
        #expect(kindle)
        let horizontal = EPUBRenditionParser.declaresVerticalWriting(
            primaryWritingMode: "horizontal-lr", styleSheets: ["body { writing-mode: horizontal-tb; }"], documents: []
        )
        #expect(!horizontal)
    }

    @Test func verticalBookDeclaresRightToLeft() throws {
        let url = try makeEPUB(meta: "", spineAttributes: "", itemProperties: ["", ""], pageHead: "",
                               css: "html { -epub-writing-mode: vertical-rl; }")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let publication = try EPUBPublication(url: url)
        let direction = publication.declaredDirection()
        #expect(direction.vertical)
        #expect(direction.rightToLeft)
        #expect(!publication.isFixedLayout)
    }

    // MARK: - 测试书

    private func makeEPUB(meta: String, spineAttributes: String, itemProperties: [String], pageHead: String,
                          css: String = "p { margin: 0; }") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("layout.epub")
        let refs = itemProperties.enumerated().map { index, properties in
            properties.isEmpty ? #"<itemref idref="p\#(index)"/>"# : #"<itemref idref="p\#(index)" properties="\#(properties)"/>"#
        }.joined()
        let opf = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
          <dc:identifier id="id">layout-test</dc:identifier><dc:title>版式测试</dc:title><dc:language>ja</dc:language>
          \(meta)
        </metadata>
        <manifest>
          <item id="p0" href="Text/p0.xhtml" media-type="application/xhtml+xml"/>
          <item id="p1" href="Text/p1.xhtml" media-type="application/xhtml+xml"/>
          <item id="css" href="Styles/book.css" media-type="text/css"/>
        </manifest>
        <spine\(spineAttributes)><itemref idref="p0"/></spine>
        </package>
        """.replacingOccurrences(of: #"<itemref idref="p0"/>"#, with: refs)
        func page(_ index: Int) -> String {
            """
            <html xmlns="http://www.w3.org/1999/xhtml"><head>\(pageHead)<title>第\(index)页</title>
            <link rel="stylesheet" type="text/css" href="../Styles/book.css"/></head>
            <body><p>第\(index)页的文字。</p></body></html>
            """
        }
        let files: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(#"<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/Text/p0.xhtml", Data(page(0).utf8)),
            ("OEBPS/Text/p1.xhtml", Data(page(1).utf8)),
            ("OEBPS/Styles/book.css", Data(css.utf8)),
        ]
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in files {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count),
                                 compressionMethod: path == "mimetype" ? .none : .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return url
    }
}

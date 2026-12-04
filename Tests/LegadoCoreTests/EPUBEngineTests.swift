import CoreGraphics
import CoreText
import Foundation
import Testing
import ZIPFoundation
@testable import LegadoCore

/// 自研 EPUB 引擎：OPF / spine / 目录解析、XHTML → 富文本、CoreText 分页的确定性、换排版后位置还原。
struct EPUBEngineTests {
    // MARK: - 解析

    @Test func parsesPackageSpineOrderMetadataNavTOCAndCover() throws {
        let url = try makeEPUB(epub3: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let publication = try EPUBPublication(url: url)
        #expect(publication.packagePath == "OEBPS/content.opf")
        #expect(publication.metadata.title == "引擎测试")
        #expect(publication.metadata.creators == ["作者甲", "作者乙"])
        #expect(publication.metadata.language == "zh")
        // spine 顺序以 <spine> 为准，不是 manifest 顺序；linear="no" 的条目保留但做标记。
        #expect(publication.spine.map(\.path) == ["OEBPS/Text/cover.xhtml", "OEBPS/Text/ch1.xhtml", "OEBPS/Text/ch2.xhtml", "OEBPS/Text/notes.xhtml"])
        #expect(publication.spine.map(\.linear) == [true, true, true, false])
        #expect(publication.spine.allSatisfy { $0.byteSize > 0 })
        #expect(publication.coverImagePath == "OEBPS/Images/cover.png")
        #expect(publication.toc.map(\.title) == ["封面", "第一章", "第一节", "第二章"])
        #expect(publication.toc.map(\.depth) == [0, 0, 1, 0])
        #expect(publication.toc[2].path == "OEBPS/Text/ch1.xhtml")
        #expect(publication.toc[2].fragment == "s1")
        #expect(publication.spineIndex(forPath: "OEBPS/Text/ch2.xhtml") == 2)
        let size = try #require(publication.imageSize(at: "OEBPS/Images/cover.png"))
        #expect(size.width == 64 && size.height == 96)
    }

    @Test func fallsBackToNCXWithNestedNavPoints() throws {
        let url = try makeEPUB(epub3: false)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let publication = try EPUBPublication(url: url)
        #expect(publication.toc.map(\.title) == ["封面", "第一章", "第一节", "第二章"])
        #expect(publication.toc.map(\.depth) == [0, 0, 1, 0])
        #expect(publication.toc[2].fragment == "s1")
    }

    @Test func resolvesRelativeHrefs() {
        #expect(EPUBPublication.resolve("../Images/a%20b.png", relativeTo: "OEBPS/Text/ch1.xhtml")?.path == "OEBPS/Images/a b.png")
        #expect(EPUBPublication.resolve("#n1", relativeTo: "OEBPS/Text/ch1.xhtml")?.path == "OEBPS/Text/ch1.xhtml")
        #expect(EPUBPublication.resolve("#n1", relativeTo: "OEBPS/Text/ch1.xhtml")?.fragment == "n1")
        #expect(EPUBPublication.resolve("https://example.com", relativeTo: "a.xhtml") == nil)
        #expect(EPUBPublication.resolve("../../../etc/passwd", relativeTo: "a.xhtml") == nil)
    }

    // MARK: - 样式与内容

    @Test func cssCascadeUsesSpecificityAndDescendants() {
        let sheet = EPUBStyleSheet.parse("""
        /* 注释 */ p { text-indent: 2em; } .center { text-align: center; } div.box p.note { color: #c00; }
        @font-face { font-family: x; src: url(x.ttf); } @media screen { h1 { font-size: 2em; } }
        """)
        let html = "<div class='box'><p class='note center' id='x'>文字</p></div><h1>标题</h1>"
        let content = EPUBContentBuilder.build(html: html, path: "a.xhtml", typesetting: EPUBTypesetting())
        #expect(content.text.contains("文字"))
        #expect(sheet.rules.count == 4)
        #expect(EPUBStyleSheet.parseSelector("div.box p.note")?.1 == 22)
        #expect(EPUBStyleSheet.parseSelector("a:hover") == nil)
    }

    @Test func buildsHeadingsRubyImagesAnchorsAndLinks() throws {
        let url = try makeEPUB(epub3: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let publication = try EPUBPublication(url: url)
        let typesetting = EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520)
        let chapter = try EPUBContentBuilder.build(publication: publication, spineIndex: 1, typesetting: typesetting)
        #expect(chapter.title == "第一章")
        let text = chapter.text
        #expect(text.hasPrefix("第一章"))
        #expect(!text.contains("　　"), "段首全角空格交给缩进，不留在文字里")
        #expect(text.contains("漢字"))
        #expect(!text.contains("かんじ"), "注音不进正文文字")
        var rubyCount = 0
        var images: [EPUBImageRun] = []
        var links: [EPUBLinkTarget] = []
        let whole = NSRange(location: 0, length: chapter.length)
        chapter.attributedString.enumerateAttributes(in: whole, options: []) { attributes, _, _ in
            if attributes[NSAttributedString.Key(kCTRubyAnnotationAttributeName as String)] != nil { rubyCount += 1 }
            if let image = attributes[EPUBAttribute.image] as? EPUBImageRun { images.append(image) }
            if let link = attributes[EPUBAttribute.link] as? EPUBLinkTarget { links.append(link) }
        }
        #expect(rubyCount == 1)
        // 章首题图：按版心宽度等比缩放（64×96 → 宽不超过 320，比例不变）。
        let headImage = try #require(images.first)
        #expect(headImage.path == "OEBPS/Images/cover.png")
        #expect(!headImage.fullPage)
        #expect(abs(headImage.size.height / headImage.size.width - 1.5) < 0.01)
        #expect(headImage.size.height <= 520)
        let note = try #require(links.first)
        #expect(note.isNoteRef)
        #expect(note.path == "OEBPS/Text/notes.xhtml")
        #expect(note.fragment == "n1")
        let anchor = try #require(chapter.anchors["s1"])
        #expect((text as NSString).substring(from: anchor).hasPrefix("第一节"))
        #expect(EPUBContentBuilder.footnoteText(publication: publication, path: "OEBPS/Text/notes.xhtml", fragment: "n1")?.contains("注释正文") == true)
    }

    @Test func imageOnlyDocumentBecomesFullPage() throws {
        let url = try makeEPUB(epub3: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let publication = try EPUBPublication(url: url)
        let typesetting = EPUBTypesetting(pageWidth: 320, pageHeight: 520)
        let cover = try EPUBContentBuilder.build(publication: publication, spineIndex: 0, typesetting: typesetting)
        let layout = EPUBPaginator.layout(content: cover, typesetting: typesetting)
        #expect(layout.pages.count == 1)
        #expect(layout.pages[0].fullPageImage?.path == "OEBPS/Images/cover.png")
    }

    // MARK: - 分页

    @Test func paginationIsDeterministicAndCoversEveryCharacter() throws {
        let html = longChapter()
        let typesetting = EPUBTypesetting(fontSize: 18, lineSpacing: 8, paragraphSpacing: 6, pageWidth: 300, pageHeight: 420)
        let first = EPUBPaginator.layout(content: EPUBContentBuilder.build(html: html, path: "c.xhtml", typesetting: typesetting), typesetting: typesetting)
        let second = EPUBPaginator.layout(content: EPUBContentBuilder.build(html: html, path: "c.xhtml", typesetting: typesetting), typesetting: typesetting)
        #expect(first.pages.count > 3)
        #expect(first.pages.map(\.range) == second.pages.map(\.range))
        #expect(first.pages.first?.range.location == 0)
        #expect(first.pages.last.map { NSMaxRange($0.range) } == first.content.length)
        for index in first.pages.indices.dropFirst() {
            #expect(first.pages[index].range.location == NSMaxRange(first.pages[index - 1].range))
            #expect(first.pages[index].range.length > 0)
        }
        // 强制分页：page-break-before 的段落从新页开始。
        let breakHTML = "<p>前一段。</p><p style='page-break-before: always'>新的一页。</p>"
        let breakContent = EPUBContentBuilder.build(html: breakHTML, path: "b.xhtml", typesetting: typesetting)
        let breakLayout = EPUBPaginator.layout(content: breakContent, typesetting: typesetting)
        #expect(breakLayout.pages.count == 2)
        #expect((breakContent.text as NSString).substring(with: breakLayout.pages[1].range).hasPrefix("新的一页"))
    }

    @Test func positionSurvivesFontAndMarginChanges() {
        let html = longChapter()
        let small = EPUBTypesetting(fontSize: 16, lineSpacing: 6, pageWidth: 320, pageHeight: 480)
        var large = small
        large.fontSize = 26
        large.lineSpacing = 14
        large.pageWidth = 280
        let smallContent = EPUBContentBuilder.build(html: html, path: "c.xhtml", typesetting: small)
        let largeContent = EPUBContentBuilder.build(html: html, path: "c.xhtml", typesetting: large)
        // 文字与排版设置无关，偏移在任何设置下都指向同一个字。
        #expect(smallContent.text == largeContent.text)
        let smallLayout = EPUBPaginator.layout(content: smallContent, typesetting: small)
        let largeLayout = EPUBPaginator.layout(content: largeContent, typesetting: large)
        #expect(largeLayout.pages.count > smallLayout.pages.count)
        let page = smallLayout.pages[smallLayout.pages.count / 2]
        let position = EPUBReadingPosition(spine: 3, offset: page.range.location)
        let restored = EPUBReadingPosition(json: position.json)
        #expect(restored == position)
        let target = largeLayout.pages[largeLayout.pageIndex(forOffset: restored!.offset)]
        #expect(NSLocationInRange(position.offset, target.range))
        // 再换回小字号，回到原来那一页。
        #expect(smallLayout.pageIndex(forOffset: target.range.location) <= smallLayout.pageIndex(forOffset: position.offset))
        #expect(smallLayout.pages[smallLayout.pageIndex(forOffset: position.offset)].range == page.range)
    }

    @Test func readingPositionIgnoresForeignLocatorJSON() {
        #expect(EPUBReadingPosition(json: #"{"href":"Text/ch1.xhtml","locations":{"progression":0.5}}"#) == nil)
        #expect(EPUBReadingPosition(json: nil) == nil)
        #expect(EPUBReadingPosition(json: #"{"engine":"native","spine":2,"offset":10}"#) == EPUBReadingPosition(spine: 2, offset: 10))
    }

    @Test func verticalLayoutPaginates() {
        let typesetting = EPUBTypesetting(fontSize: 18, vertical: true, pageWidth: 300, pageHeight: 420)
        let content = EPUBContentBuilder.build(html: longChapter(), path: "c.xhtml", typesetting: typesetting)
        let layout = EPUBPaginator.layout(content: content, typesetting: typesetting)
        #expect(layout.pages.count > 1)
        #expect(layout.pages.last.map { NSMaxRange($0.range) } == content.length)
    }

    // MARK: - 测试书

    private func longChapter() -> String {
        var body = "<h1>长章节</h1>"
        for index in 0..<60 {
            body += "<p>　　第\(index)段：这是一段用来测试分页的正文，包含足够多的文字，让每一页都能排满好几行，换字号以后页数会明显变化。</p>"
        }
        return "<html><head><title>长章节</title></head><body>\(body)</body></html>"
    }

    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABgCAIAAAAip+O/AAABxklEQVR4nNXCA3YjAABF0becsW12bNdIGptt7Nq2bXeMjc06/j2XI8UG6RwtMUrnWGmtdI6XmaRzotwsnZMVFumcqrRK53SVTTpnqu3SOVvjkM45g1M6540u6VyodUvnoskjnUtmr3QuW3zSuWL1S+eqLSCda/agdK47QtK54QxL56arTjq33PXSue2JSOeONyqdu76YdO7549K5H0hI50EwKZ2HoZR0isJp6Tyqy0jncX1WOk8iOek8jeal8yxWkM7zeIN0XiQapfMy2SSdV6lm6bxOt0jnTaZVOm+zbdJ5l2uXzvt8h3Q+FDql87GhSzqfGrul87mpRzpfmnulU9zSJ52S1n7plLYNSKesfVA65R1D0qnoHJZOZdeIdKq6R6VT3TMmnZrecekY+iakY+yflE7twJR0TIPT0jEPzUjHMjwrHevInHRso/PSsY8tSMcxvigd58SSdFyTy9JxT61IxzO9Kh3vzJp0fLPr0vHPbUgnML8pneDClnRCi9vSCS/tSKdueVc69St70oms7ksnunYgndj6oXTiG1+lk9j8Jp3k1nfppLZ/SCe981M6md1f0snu/ZZObv+PdPIHf6VTOPwn/T/zbe3/96qaXAAAAABJRU5ErkJggg==")!

    private func makeEPUB(epub3: Bool) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("engine.epub")
        let nav = epub3 ? #"<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"# : ""
        let opf = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="\(epub3 ? "3.0" : "2.0")" unique-identifier="id">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
          <dc:identifier id="id">engine-test</dc:identifier><dc:title>引擎测试</dc:title>
          <dc:creator opf:role="aut">作者甲</dc:creator><dc:creator>作者乙</dc:creator><dc:language>zh</dc:language>
          <meta name="cover" content="cover-image"/>
        </metadata>
        <manifest>
          <item id="ch2" href="Text/ch2.xhtml" media-type="application/xhtml+xml"/>
          <item id="ch1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
          <item id="cover" href="Text/cover.xhtml" media-type="application/xhtml+xml"/>
          <item id="notes" href="Text/notes.xhtml" media-type="application/xhtml+xml"/>
          <item id="cover-image" href="Images/cover.png" media-type="image/png"\(epub3 ? " properties=\"cover-image\"" : "")/>
          <item id="css" href="Styles/book.css" media-type="text/css"/>
          <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
          \(nav)
        </manifest>
        <spine toc="ncx"><itemref idref="cover"/><itemref idref="ch1"/><itemref idref="ch2"/><itemref idref="notes" linear="no"/></spine>
        </package>
        """
        let ncx = """
        <?xml version="1.0" encoding="utf-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><navMap>
        <navPoint id="p0"><navLabel><text>封面</text></navLabel><content src="Text/cover.xhtml"/></navPoint>
        <navPoint id="p1"><navLabel><text>第一章</text></navLabel><content src="Text/ch1.xhtml"/>
          <navPoint id="p2"><navLabel><text>第一节</text></navLabel><content src="Text/ch1.xhtml#s1"/></navPoint>
        </navPoint>
        <navPoint id="p3"><navLabel><text>第二章</text></navLabel><content src="Text/ch2.xhtml"/></navPoint>
        </navMap></ncx>
        """
        let navXHTML = """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>目录</title></head><body>
        <nav epub:type="toc"><ol>
          <li><a href="Text/cover.xhtml">封面</a></li>
          <li><a href="Text/ch1.xhtml">第一章</a><ol><li><a href="Text/ch1.xhtml#s1">第一节</a></li></ol></li>
          <li><a href="Text/ch2.xhtml">第二章</a></li>
        </ol></nav></body></html>
        """
        let chapter1 = """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <head><title>第一章</title><link rel="stylesheet" type="text/css" href="../Styles/book.css"/></head>
        <body><h1 class="title">第一章</h1><div class="head"><img src="../Images/cover.png" alt="题图"/></div>
        <p>　　正文第一段，<ruby>漢字<rp>(</rp><rt>かんじ</rt><rp>)</rp></ruby>有注音。<a epub:type="noteref" href="notes.xhtml#n1">[1]</a></p>
        <h2 id="s1">第一节</h2><p>　　第一节的内容。</p></body></html>
        """
        let files: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(#"<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/toc.ncx", Data(ncx.utf8)),
            ("OEBPS/nav.xhtml", Data(navXHTML.utf8)),
            ("OEBPS/Text/cover.xhtml", Data(#"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>封面</title></head><body><div><svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 64 96"><image xlink:href="../Images/cover.png" width="64" height="96"/></svg></div></body></html>"#.utf8)),
            ("OEBPS/Text/ch1.xhtml", Data(chapter1.utf8)),
            ("OEBPS/Text/ch2.xhtml", Data(#"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>第二章</title></head><body><h1>第二章</h1><p>第二章正文。</p></body></html>"#.utf8)),
            ("OEBPS/Text/notes.xhtml", Data(#"<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body><aside epub:type="footnote" id="n1"><p>注释正文：漢字的读音。</p></aside></body></html>"#.utf8)),
            ("OEBPS/Styles/book.css", Data("h1.title { text-align: center; color: #b22222; } p { text-indent: 2em; margin: 0; } div.head { text-align: center; } img { width: 100%; }".utf8)),
            ("OEBPS/Images/cover.png", png)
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

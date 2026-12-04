import XCTest
import UIKit
import ZIPFoundation
@testable import Legado

/// 自研 EPUB 阅读器（CoreText）：导入后打开即有内容、整页翻页、换字号后位置不变、各翻页方式都能装好并画出来。
@MainActor
final class EPUBReaderIntegrationTests: XCTestCase {
    func testOpensImmediatelyTurnsPagesAndRestoresPositionAfterFontChange() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("layout.epub")
        try makeEPUB(at: url)
        let report = try LocalBookService().openFile(at: url)
        XCTAssertNotNil(report.book.coverUrl)
        let chapter = try XCTUnwrap(report.chapters.first { $0.title == "图文正文" })

        var style = EPUBPaneStyle()
        style.pageAnimation = 4
        style.fontSize = 18
        let controller = EPUBNativeReaderController(book: report.book, chapters: report.chapters,
                                                    initialIndex: chapter.index, startPosition: nil, style: style)
        XCTAssertNil(controller.openError)
        var locations: [EPUBReadingPosition] = []
        controller.onLocation = { position, _, _, _, _ in locations.append(position) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()

        // 打开即排好当前章（同步），不需要等待。
        XCTAssertFalse(locations.isEmpty)
        XCTAssertEqual(controller.currentBookChapter?.index, chapter.index)
        let start = controller.currentPosition
        XCTAssertEqual(start.spine, 1)

        // 翻到下一页（无动画）：位置前进；再翻回来回到原位。
        controller.turn(1)
        XCTAssertGreaterThan(controller.currentPosition.offset, start.offset)
        let second = controller.currentPosition
        controller.turn(-1)
        XCTAssertEqual(controller.currentPosition, start)
        controller.turn(1)
        XCTAssertEqual(controller.currentPosition, second)

        // 换大字号：还在同一章，偏移仍落在当前页里（锚点不变）。
        style.fontSize = 28
        controller.apply(style)
        controller.view.layoutIfNeeded()
        XCTAssertEqual(controller.currentPosition.spine, second.spine)
        XCTAssertEqual(controller.currentPosition.offset, second.offset)

        // 重新打开（存下的位置）：回到同一处。
        let reopened = EPUBNativeReaderController(book: report.book, chapters: report.chapters, initialIndex: chapter.index,
                                                  startPosition: EPUBReadingPosition(json: second.json), style: style)
        window.rootViewController = reopened
        reopened.view.layoutIfNeeded()
        XCTAssertEqual(reopened.currentPosition, second)
        XCTAssertGreaterThan(reopened.chapterProgression, 0)

        // 每种翻页方式都能装好并把整页画出来。
        for mode in [0, 1, 2, 3, 4] {
            style.pageAnimation = mode
            reopened.apply(style)
            reopened.view.layoutIfNeeded()
            let renderer = UIGraphicsImageRenderer(bounds: reopened.view.bounds)
            let image = renderer.image { context in reopened.view.layer.render(in: context.cgContext) }
            XCTAssertGreaterThan(image.size.width, 0, "mode \(mode)")
            XCTAssertEqual(reopened.currentPosition.spine, second.spine, "mode \(mode)")
        }

        // 目录跳转：回到封面（整页图片）。
        reopened.go(toChapter: report.chapters[0].index)
        XCTAssertEqual(reopened.currentPosition.spine, 0)
    }

    private func makeEPUB(at url: URL) throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABgCAIAAAAip+O/AAABxklEQVR4nNXCA3YjAABF0becsW12bNdIGptt7Nq2bXeMjc06/j2XI8UG6RwtMUrnWGmtdI6XmaRzotwsnZMVFumcqrRK53SVTTpnqu3SOVvjkM45g1M6540u6VyodUvnoskjnUtmr3QuW3zSuWL1S+eqLSCda/agdK47QtK54QxL56arTjq33PXSue2JSOeONyqdu76YdO7549K5H0hI50EwKZ2HoZR0isJp6Tyqy0jncX1WOk8iOek8jeal8yxWkM7zeIN0XiQapfMy2SSdV6lm6bxOt0jnTaZVOm+zbdJ5l2uXzvt8h3Q+FDql87GhSzqfGrul87mpRzpfmnulU9zSJ52S1n7plLYNSKesfVA65R1D0qnoHJZOZdeIdKq6R6VT3TMmnZrecekY+iakY+yflE7twJR0TIPT0jEPzUjHMjwrHevInHRso/PSsY8tSMcxvigd58SSdFyTy9JxT61IxzO9Kh3vzJp0fLPr0vHPbUgnML8pneDClnRCi9vSCS/tSKdueVc69St70oms7ksnunYgndj6oXTiG1+lk9j8Jp3k1nfppLZ/SCe981M6md1f0snu/ZZObv+PdPIHf6VTOPwn/T/zbe3/96qaXAAAAABJRU5ErkJggg==")!
        var paragraphs = ""
        for index in 0..<80 {
            paragraphs += "<p>　　第\(index)段：图片与表格保留在原位置，这一段文字用来把章节撑到好几页，检验翻页和位置还原。</p>"
        }
        let files: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(##"<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"##.utf8)),
            ("book.opf", Data("""
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">layout-test</dc:identifier><dc:title>图文回归</dc:title><dc:language>zh</dc:language></metadata>
            <manifest><item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>
            <item id="body" href="Text/chapter.xhtml" media-type="application/xhtml+xml"/>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="image" href="Images/cover.png" media-type="image/png" properties="cover-image"/>
            <item id="css" href="Styles/book.css" media-type="text/css"/></manifest>
            <spine><itemref idref="cover"/><itemref idref="body"/></spine></package>
            """.utf8)),
            ("cover.xhtml", Data(##"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>封面</title></head><body><svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 100 140"><image xlink:href="Images/cover.png" width="100" height="140"/></svg></body></html>"##.utf8)),
            ("Text/chapter.xhtml", Data(##"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>图文正文</title><link rel="stylesheet" href="../Styles/book.css"/></head><body><h1 id="body">图文正文</h1><img id="illustration" src="../Images/cover.png" alt="内嵌插图"/>"##.utf8)
                + Data(paragraphs.utf8)
                + Data(##"<table><tr><td>项目</td><td>数值</td></tr></table><p><a href="#note">脚注</a></p><aside id="note">脚注内容</aside></body></html>"##.utf8)),
            ("nav.xhtml", Data(##"<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>目录</title></head><body><nav epub:type="toc"><ol><li><a href="cover.xhtml">封面</a></li><li><a href="Text/chapter.xhtml#body">图文正文</a></li></ol></nav></body></html>"##.utf8)),
            ("Styles/book.css", Data("table { border: 3px solid #123456; } img { max-width: 80%; } h1 { text-align: center; }".utf8)),
            ("Images/cover.png", png)
        ]
        let archive = try Archive(url: url, accessMode: .create)
        for (name, data) in files {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .none) { offset, size in
                data.subdata(in: Int(offset)..<(Int(offset) + size))
            }
        }
    }
}

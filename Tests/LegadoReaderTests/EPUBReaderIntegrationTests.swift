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

    /// 回归：章首页标题是红色时，后面的正文画出来不能变红（CoreText 画完带颜色的字不恢复填充色）。
    func testRedChapterTitleDoesNotTintBodyText() throws {
        var body = "<h2 class=\"head\">第一章<br/><b></b></h2>"
        for index in 0..<30 { body += "<p>第\(index)段正文，这里的文字应当使用主题颜色（黑色），而不是标题的红色。</p>" }
        let html = "<html><head><style>h2 { color: #b50a02; font-size: 1em; } p { text-indent: 2em; }</style></head><body>\(body)</body></html>"
        let typesetting = EPUBTypesetting(fontSize: 18, lineSpacing: 10, paragraphSpacing: 6, letterSpacing: 0, pageWidth: 330, pageHeight: 700)
        let content = EPUBContentBuilder.build(html: html, path: "Text/A-1.xhtml", typesetting: typesetting)
        let layout = EPUBPaginator.layout(content: content, typesetting: typesetting)
        let page = try XCTUnwrap(layout.pages.first)
        XCTAssertGreaterThan(page.lines.count, 3)
        let geometry = EPUBPageGeometry(size: CGSize(width: 390, height: 780), contentRect: CGRect(x: 30, y: 40, width: 330, height: 700),
                                        headerRect: .zero, footerRect: .zero)
        let appearance = EPUBPageAppearance(background: .white, text: .black, backgroundImage: nil, showsHeader: false, showsFooter: false)
        let view = EPUBPageView(publication: nil, geometry: geometry, appearance: appearance,
                                chrome: EPUBPageChrome(title: "", pageText: "", percent: ""))
        view.layout = layout
        view.pageIndex = 0
        let pixels = try render(view)
        let titleBottom = 40 + page.lines[0].baseline + page.lines[0].descent
        let bodyTop = 40 + page.lines[1].baseline - page.lines[1].ascent
        XCTAssertGreaterThan(pixels.count(in: 0..<titleBottom, where: Self.isRed), 10, "标题是红色")
        XCTAssertEqual(pixels.count(in: bodyTop..<780, where: Self.isRed), 0, "正文不能是红色")
        XCTAssertGreaterThan(pixels.count(in: bodyTop..<780, where: Self.isDark), 100, "正文是主题色（黑色）")
    }

    /// 原书排版的朗读高亮和书源书 / TXT 的文字阅读页同一种样式：正在读的文字改成高亮色，不画底色块；
    /// 书里自带颜色的字（红色标题）也改成高亮色，高亮范围以外的文字不受影响。
    func testSpeechHighlightRecolorsTextInsteadOfDrawingABox() throws {
        var body = "<h2 class=\"head\">第一章</h2>"
        for index in 0..<30 { body += "<p>第\(index)段正文，朗读到这里时这一段的文字改用高亮颜色显示，不再画底色块。</p>" }
        let html = "<html><head><style>h2 { color: #b50a02; font-size: 1em; } p { text-indent: 2em; }</style></head><body>\(body)</body></html>"
        let typesetting = EPUBTypesetting(fontSize: 18, lineSpacing: 10, paragraphSpacing: 6, letterSpacing: 0, pageWidth: 330, pageHeight: 700)
        let content = EPUBContentBuilder.build(html: html, path: "Text/A-1.xhtml", typesetting: typesetting)
        let layout = EPUBPaginator.layout(content: content, typesetting: typesetting)
        let page = try XCTUnwrap(layout.pages.first)
        let text = layout.content.text as NSString
        func line(containing marker: String) throws -> EPUBLaidLine {
            let location = text.range(of: marker).location
            XCTAssertNotEqual(location, NSNotFound)
            return try XCTUnwrap(page.lines.first { NSLocationInRange(location, $0.range) })
        }
        let title = try line(containing: "第一章")
        let first = try line(containing: "第0段")
        let later = try line(containing: "第2段")
        let geometry = EPUBPageGeometry(size: CGSize(width: 390, height: 780), contentRect: CGRect(x: 30, y: 40, width: 330, height: 700),
                                        headerRect: .zero, footerRect: .zero)
        let appearance = EPUBPageAppearance(background: .white, text: .black, backgroundImage: nil, showsHeader: false, showsFooter: false)
        let view = EPUBPageView(publication: nil, geometry: geometry, appearance: appearance,
                                chrome: EPUBPageChrome(title: "", pageText: "", percent: ""))
        view.layout = layout
        view.pageIndex = 0
        view.highlightColor = UIColor(red: 0, green: 0, blue: 1, alpha: 1)
        view.highlight = NSRange(location: title.range.location, length: NSMaxRange(first.range) - title.range.location)
        let pixels = try render(view)
        func band(_ line: EPUBLaidLine) -> Range<CGFloat> { (40 + line.baseline - line.ascent)..<(40 + line.baseline + line.descent) }
        let isBlue: (UInt8, UInt8, UInt8) -> Bool = { r, g, b in b > 150 && r < 90 && g < 90 }
        XCTAssertGreaterThan(pixels.count(in: band(title), where: isBlue), 10, "红色标题在朗读范围里也改成高亮色")
        XCTAssertEqual(pixels.count(in: band(title), where: Self.isRed), 0)
        XCTAssertGreaterThan(pixels.count(in: band(first), where: isBlue), 10, "正在读的正文是高亮色")
        let white = pixels.count(in: band(first)) { r, g, b in r > 245 && g > 245 && b > 245 }
        let total = pixels.count(in: band(first)) { _, _, _ in true }
        XCTAssertGreaterThan(Double(white) / Double(max(total, 1)), 0.4, "字与字之间还是纸色，不再画底色块")
        XCTAssertEqual(pixels.count(in: band(later), where: isBlue), 0, "高亮范围外的文字不变色")
        XCTAssertGreaterThan(pixels.count(in: band(later), where: Self.isDark), 10)
    }

    /// 回归：封面（SVG 包着的图片）整页画出来，不是空白页。
    func testFullPageCoverImageIsDrawn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("cover.epub")
        try makeEPUB(at: url)
        let publication = try EPUBPublication(url: url)
        let typesetting = EPUBTypesetting(fontSize: 18, pageWidth: 330, pageHeight: 700)
        let layout = EPUBPaginator.layout(content: try EPUBContentBuilder.build(publication: publication, spineIndex: 0, typesetting: typesetting),
                                          typesetting: typesetting)
        XCTAssertEqual(layout.pages.count, 1)
        XCTAssertNotNil(layout.pages[0].fullPageImage)
        let geometry = EPUBPageGeometry(size: CGSize(width: 390, height: 780), contentRect: CGRect(x: 30, y: 40, width: 330, height: 700),
                                        headerRect: .zero, footerRect: .zero)
        let appearance = EPUBPageAppearance(background: .white, text: .black, backgroundImage: nil, showsHeader: false, showsFooter: false)
        let view = EPUBPageView(publication: publication, geometry: geometry, appearance: appearance,
                                chrome: EPUBPageChrome(title: "", pageText: "", percent: ""))
        view.layout = layout
        view.pageIndex = 0
        let pixels = try render(view)
        XCTAssertGreaterThan(pixels.count(in: 0..<780, where: { r, g, b in abs(Int(r) - 255) + abs(Int(g) - 255) + abs(Int(b) - 255) > 60 }), 5_000,
                             "整页图片应当画满大部分页面")
    }

    /// 回归：页脚右侧「页数及进度」两项（第1页/共8页、0.4%）不能叠在一起；左侧长章节名截短，不压到右侧。
    func testTipBandItemsNeverOverlap() {
        let values = ReaderTipValues(bookName: "测试书", chapterTitle: "第8章 吓不死你，这是一个特别特别长的章节名字", page: 1, totalPages: 8,
                                     chapterNumber: 8, chapterCount: 200, chapterFraction: 0, totalFraction: 0.004,
                                     date: Date(), battery: 80, readingSeconds: 0)
        UserDefaults.standard.removeObject(forKey: "tipFooterLeft")
        UserDefaults.standard.removeObject(forKey: "tipFooterRight")
        UserDefaults.standard.removeObject(forKey: "tipFooterMiddle")
        let footer = ReaderTipLayoutStore.migratedFromSlots().filter { $0.band == 1 }
        XCTAssertEqual(footer.map(\.kind), [.chapterTitle, .chapterProgressText, .totalProgress])
        let font = UIFont.systemFont(ofSize: 12)
        for width in [200.0, 280.0, 343.0, 700.0] {
            let placed = ReaderTipBandLayout.place(footer, values: values, font: font, total: CGFloat(width))
                .sorted { $0.leading < $1.leading }
            for (a, b) in zip(placed, placed.dropFirst()) {
                XCTAssertLessThanOrEqual(a.leading + a.width, b.leading - 1, "宽 \(width)：\(a.component.kind) 与 \(b.component.kind) 重叠")
            }
            XCTAssertGreaterThanOrEqual(placed.first?.leading ?? -1, 0)
            XCTAssertLessThanOrEqual((placed.last?.leading ?? 0) + (placed.last?.width ?? 0), CGFloat(width) + 0.5)
            // 原来的先后顺序：页数在前、进度在后。
            let pages = placed.first { $0.component.kind == .chapterProgressText }!
            let total = placed.first { $0.component.kind == .totalProgress }!
            XCTAssertLessThan(pages.leading, total.leading)
        }
    }

    /// EPUB 页面按页眉页脚组件画页眉页脚（不崩、画出东西），页码组件在上下滚动（page = 0）时不画。
    func testEPUBPageDrawsTipComponents() throws {
        let components = [
            ReaderTipComponent(kind: .chapterTitle, band: 1, x: 0.04),
            ReaderTipComponent(kind: .chapterProgressText, band: 1, x: 0.8),
            ReaderTipComponent(kind: .totalProgress, band: 1, x: 0.96),
            ReaderTipComponent(kind: .batteryIcon, band: 0, x: 0.96),
            ReaderTipComponent(kind: .time, band: 0, x: 0.04)
        ]
        let geometry = EPUBPageGeometry(size: CGSize(width: 390, height: 780), contentRect: CGRect(x: 30, y: 60, width: 330, height: 640),
                                        headerRect: CGRect(x: 16, y: 20, width: 358, height: 16),
                                        footerRect: CGRect(x: 16, y: 740, width: 358, height: 16))
        var appearance = EPUBPageAppearance(background: .white, text: .black, backgroundImage: nil, showsHeader: true, showsFooter: true)
        appearance.tips = EPUBTipConfiguration(firstPage: components, body: components)
        let chrome = EPUBPageChrome(title: "第8章 吓不死你", pageText: "1/8", percent: "0.4%", bookName: "书", page: 1, totalPages: 8,
                                    chapterNumber: 8, chapterCount: 20, chapterFraction: 0, totalFraction: 0.004, isFirstPage: true)
        let view = EPUBPageView(publication: nil, geometry: geometry, appearance: appearance, chrome: chrome)
        let pixels = try render(view)
        XCTAssertGreaterThan(pixels.count(in: 736..<760, where: Self.isDark), 20, "页脚画出了文字")
        XCTAssertGreaterThan(pixels.count(in: 16..<40, where: Self.isDark), 10, "页眉画出了时间和电量")
    }

    private struct Pixels {
        let data: [UInt8]
        let width: Int
        let height: Int
        let scale: CGFloat

        func count(in rows: Range<CGFloat>, where predicate: (UInt8, UInt8, UInt8) -> Bool) -> Int {
            let start = max(Int(rows.lowerBound * scale), 0)
            let end = min(Int(rows.upperBound * scale), height)
            guard start < end else { return 0 }
            var total = 0
            for y in start..<end {
                for x in 0..<width {
                    let index = (y * width + x) * 4
                    if predicate(data[index], data[index + 1], data[index + 2]) { total += 1 }
                }
            }
            return total
        }
    }

    private static func isRed(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool { r > 120 && g < 90 && b < 90 && Int(r) - Int(g) > 60 }
    private static func isDark(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool { r < 90 && g < 90 && b < 90 }

    private func render(_ view: EPUBPageView) throws -> Pixels {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { context in
            UIColor.white.setFill()
            context.fill(view.bounds)
            view.draw(view.bounds)
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let width = cgImage.width
        let height = cgImage.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn)
        return Pixels(data: data, width: width, height: height, scale: CGFloat(height) / view.bounds.height)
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

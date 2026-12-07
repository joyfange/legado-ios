import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import LegadoCore

/// EPUB 引擎第三轮：表格跨行 / 单元格搜索 / 竖排表格、编辑正文按净化前的文字记位置、MathML、SVG 渐变 / 文字 / use / 滤镜。
struct EPUBTableMathSVGTests {
    private func rows(_ content: EPUBChapterContent) -> [EPUBTableRow] {
        content.tableRows.map { $0.row }
    }

    // MARK: - 表格

    /// rowspan：跨行单元格画满它跨的几行，下面一行跳过被占的列；整组在分页时不分开。
    @Test func rowspanMergesCellsAndKeepsRowsTogether() throws {
        let html = """
        <p>前文</p><table border="1"><tr><td rowspan="2">合并</td><td>甲</td></tr><tr><td>乙</td></tr>
        <tr><td>丙</td><td>丁</td></tr></table><p>后文</p>
        """
        let typesetting = EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520)
        let content = EPUBContentBuilder.build(html: html, path: "r.xhtml", typesetting: typesetting)
        let tableRows = rows(content)
        #expect(tableRows.count == 3)
        let merged = try #require(tableRows.first?.cells.first)
        #expect(merged.rowSpan == 2)
        #expect(abs(merged.height - (tableRows[0].height + tableRows[1].height)) < 0.5, "跨行单元格画满两行")
        #expect(tableRows[1].cells.count == 1, "第二行只有自己的一个单元格")
        #expect(tableRows[1].cells[0].x > 1, "被跨行单元格占住的第一列空出来")
        #expect(abs(tableRows[1].cells[0].x - tableRows[0].cells[1].x) < 0.5)
        #expect(tableRows[0].groupHeight > tableRows[0].height, "第一行记下整组高度")
        #expect(!tableRows[0].bottomGaps.isEmpty, "第一行底边被合并单元格盖住的一段不画")
        #expect(tableRows[2].groupHeight == 0 && tableRows[2].cells.count == 2)
        #expect(tableRows[0].plainText.contains("合并") && !tableRows[1].plainText.contains("合并"), "合并的单元格只读一次")

        // 页面只剩一点地方时，跨行的两行一起到下一页。
        let filler = String(repeating: "<p>填充的一段文字，占掉页面的大部分高度。</p>", count: 9)
        let tight = EPUBContentBuilder.build(html: filler + html, path: "r.xhtml", typesetting: typesetting)
        let layout = EPUBPaginator.layout(content: tight, typesetting: typesetting)
        let offsets = tight.tableRows.map { $0.offset }
        #expect(offsets.count == 3)
        #expect(layout.pageIndex(forOffset: offsets[0]) == layout.pageIndex(forOffset: offsets[1]), "合并的两行在同一页")
    }

    /// 单元格文字能搜到（文字画在网格里，不在正文文字里），命中位置是这一行。
    @Test func tableCellTextIsSearchable() {
        let html = "<p>开头的话</p><table><tr><td>名字</td><td>藏在表格里的关键词</td></tr></table><p>正文里也有关键词</p>"
        let content = EPUBContentBuilder.build(html: html, path: "s.xhtml", typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520))
        let matches = content.matches(of: "关键词")
        #expect(matches.count == 2)
        let inTable = matches.filter(\.inTable)
        #expect(inTable.count == 1)
        #expect(inTable.first?.offset == content.tableRows.first?.offset)
        #expect(inTable.first?.snippet.contains("藏在表格里") == true)
        #expect(matches.first?.inTable == true, "按书里的顺序：表格在前")
        // 朗读读出单元格文字。
        #expect(content.speechParagraphs(from: 0).contains { $0.text.contains("藏在表格里的关键词") })
    }

    /// 竖排：表格单独成页，按网格排（不是把单元格文字依次排成竖排文字）。
    @Test func verticalModeTablesGetGridPages() throws {
        let html = "<p>竖排正文第一段。</p><table border=\"1\"><tr><td>甲</td><td>乙</td></tr><tr><td>丙</td><td>丁</td></tr></table><p>竖排正文第二段。</p>"
        let typesetting = EPUBTypesetting(fontSize: 18, vertical: true, pageWidth: 320, pageHeight: 520)
        let content = EPUBContentBuilder.build(html: html, path: "v.xhtml", typesetting: typesetting)
        let tableRows = content.tableRows
        #expect(tableRows.count == 2)
        #expect(content.breaks.contains { $0 <= tableRows[0].offset }, "表格前分页")
        let layout = EPUBPaginator.layout(content: content, typesetting: typesetting)
        let page = layout.pages[layout.pageIndex(forOffset: tableRows[0].offset)]
        #expect(page.frame == nil && !page.lines.isEmpty, "表格页按横排逐行排（网格）")
        #expect(layout.pages.contains { $0.frame != nil }, "其它文字仍是竖排")
        let verticalForms = tableRows[0].row.cells[0].text.attribute(NSAttributedString.Key(kCTVerticalFormsAttributeName as String),
                                                                      at: 0, effectiveRange: nil) as? Bool
        #expect(verticalForms != true, "单元格文字横排")
    }

    // MARK: - 编辑正文

    /// 编辑按「替换净化之前」的文字记位置：净化规则改了，编辑仍然生效；找不到的编辑会报告数量。
    @Test func contentEditsSurviveReplaceRuleChanges() {
        let html = "<p>他说今天天气很好，我们去公园。</p><p>第二段保持不变。</p>"
        let path = "a.xhtml"
        func replacer(_ pattern: String, _ replacement: String) -> EPUBContentReplacer {
            EPUBContentReplacer(rules: [.init(name: "r", pattern: pattern, replacement: replacement, isRegex: false, timeoutMilliseconds: 0)], book: nil)
        }
        let first = EPUBTextTransformer(key: "k1", node: nil, replacer: replacer("天气", "气候"))
        let shown = EPUBContentBuilder.build(html: html, path: path, typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520, textTransform: first))
        #expect(shown.text.contains("今天气候很好"))
        // 改了紧挨着替换处的「很好」，也改了替换出来的「气候」。
        let edited = shown.text.replacingOccurrences(of: "气候很好", with: "气象不错")
        let edits = shown.anchoredEdits(to: edited)
        #expect(!edits.isEmpty && edits.allSatisfy(\.anchoredToSource))
        #expect(edits.contains { $0.original.contains("天气") }, "落在替换处的改动换回原文")

        // 同样的规则：显示的就是编辑后的文字。
        let same = EPUBTextTransformer(key: "k2", node: nil, replacer: replacer("天气", "气候"), edits: [path: [edits]])
        let again = EPUBContentBuilder.build(html: html, path: path, typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520, textTransform: same))
        #expect(again.text == edited)
        #expect(again.unappliedEdits == 0)

        // 规则改了（不再替换「天气」，改替换「公园」）：编辑仍然在，新规则也生效。
        let changed = EPUBTextTransformer(key: "k3", node: nil, replacer: replacer("公园", "花园"), edits: [path: [edits]])
        let after = EPUBContentBuilder.build(html: html, path: path, typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520, textTransform: changed))
        #expect(after.text.contains("气象不错"))
        #expect(after.text.contains("花园"))
        #expect(after.unappliedEdits == 0)

        // 原文里已经没有的改动：跳过并计数（阅读页据此提示）。
        let stale = EPUBTextEdit(location: 3, context: "不存在的", original: "前文", replacement: "x", anchor: 1)
        let missing = EPUBTextTransformer(key: "k4", node: nil, replacer: nil, edits: [path: [[stale]]])
        let skipped = EPUBContentBuilder.build(html: html, path: path, typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520, textTransform: missing))
        #expect(skipped.unappliedEdits == 1)
    }

    /// 范围换算：落在被替换处中间的范围扩到整处替换。
    @Test func offsetMapRangesExpandToWholeReplacement() {
        // 原文 0..<10，把 3..<5 换成 4 个字。
        let map = EPUBOffsetMap(passes: [[EPUBOffsetMap.Edit(location: 3, oldLength: 2, newLength: 4)]])
        #expect(map.backwardRange(NSRange(location: 4, length: 1)) == NSRange(location: 3, length: 2))
        #expect(map.forwardRange(NSRange(location: 3, length: 2)) == NSRange(location: 3, length: 4))
        #expect(map.backwardRange(NSRange(location: 8, length: 2)) == NSRange(location: 6, length: 2))
        #expect(map.backwardRange(NSRange(location: 0, length: 2)) == NSRange(location: 0, length: 2))
    }

    // MARK: - MathML

    @Test func simpleMathMLBecomesStyledText() {
        let html = """
        <p>公式<math xmlns="http://www.w3.org/1998/Math/MathML"><msup><mi>x</mi><mn>2</mn></msup><mo>+</mo><mfrac><mn>1</mn><mrow><mi>y</mi><mo>+</mo><mn>1</mn></mrow></mfrac></math>结束</p>
        <math display="block"><msqrt><mi>a</mi><mo>+</mo><mi>b</mi></msqrt></math>
        """
        let content = EPUBContentBuilder.build(html: html, path: "m.xhtml", typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520))
        let text = content.text
        #expect(text.contains("x2 + 1/(y + 1)"))
        #expect(text.contains("√(a + b)"))
        let ns = text as NSString
        let two = ns.range(of: "x2").location + 1
        let superscript = content.attributedString.attribute(NSAttributedString.Key(kCTSuperscriptAttributeName as String), at: two, effectiveRange: nil) as? NSNumber
        #expect(superscript?.intValue == 1, "指数用上标")
        let xFont = content.attributedString.attribute(NSAttributedString.Key(kCTFontAttributeName as String), at: two - 1, effectiveRange: nil)
        #expect(xFont != nil)
    }

    // MARK: - SVG

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        guard let data = image.dataProvider?.data as Data? else { return (0, 0, 0, 0) }
        let offset = y * image.bytesPerRow + x * 4
        guard offset + 3 < data.count else { return (0, 0, 0, 0) }
        return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
    }

    @Test func svgLinearGradientFillsShape() throws {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="100" height="20"><defs><linearGradient id="g">
        <stop offset="0%" stop-color="#ff0000"/><stop offset="100%" stop-color="#0000ff"/></linearGradient></defs>
        <rect width="100" height="20" fill="url(#g)"/></svg>
        """
        let image = try #require(EPUBSVGRenderer.render(svg, maxPixel: 100))
        let left = pixel(image, 3, 10)
        let right = pixel(image, 96, 10)
        #expect(left.r > 180 && left.b < 80, "左边红")
        #expect(right.b > 180 && right.r < 80, "右边蓝")
    }

    @Test func svgUseSymbolTextAndFilterAreDrawn() throws {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="120" height="60" viewBox="0 0 120 60">
        <style>.dot { fill: #00aa00; }</style>
        <defs><symbol id="s" viewBox="0 0 10 10"><circle class="dot" cx="5" cy="5" r="5"/></symbol>
        <filter id="blur"><feGaussianBlur stdDeviation="2"/></filter>
        <radialGradient id="r"><stop offset="0" stop-color="white"/><stop offset="1" stop-color="black"/></radialGradient></defs>
        <use xlink:href="#s" x="0" y="0" width="20" height="20"/>
        <text x="40" y="20" font-size="16" fill="#000">字</text>
        <rect x="80" y="0" width="30" height="20" fill="#0000ff" filter="url(#blur)"/>
        <circle cx="20" cy="45" r="12" fill="url(#r)"/>
        </svg>
        """
        let image = try #require(EPUBSVGRenderer.render(svg, maxPixel: 120))
        let dot = pixel(image, 10, 10)
        #expect(dot.g > 100 && dot.r < 60, "<use> 引用的 symbol 画出来，类选择器的颜色生效")
        var textPixels = 0
        for x in 38..<60 { for y in 4..<24 where pixel(image, x, y).a > 60 { textPixels += 1 } }
        #expect(textPixels > 5, "<text> 画出来")
        let center = pixel(image, 20, 45)
        let edge = pixel(image, 30, 45)
        #expect(center.r > edge.r, "径向渐变中心亮、边缘暗")
        #expect(pixel(image, 95, 10).b > 100, "带滤镜的图形仍然画出来")
        let root = try #require(EPUBSVGRenderer.rootElement(svg))
        let document = EPUBSVGRenderer.Document(root: root, viewport: CGSize(width: 120, height: 60), pixelSize: CGSize(width: 120, height: 60))
        let filter = try #require(document.element("url(#blur)"))
        if case .blur(let deviation)? = EPUBSVGRenderer.filterEffect(filter, document: document) {
            #expect(deviation == 2)
        } else {
            Issue.record("feGaussianBlur 应识别为模糊")
        }
        let shadowSVG = "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'><filter id='d'><feDropShadow dx='1' dy='2' stdDeviation='1'/></filter></svg>"
        let shadowRoot = try #require(EPUBSVGRenderer.rootElement(shadowSVG))
        let shadowDocument = EPUBSVGRenderer.Document(root: shadowRoot, viewport: CGSize(width: 10, height: 10), pixelSize: CGSize(width: 10, height: 10))
        if case .shadow(let offset, _, _)? = EPUBSVGRenderer.filterEffect(try #require(shadowDocument.element("#d")), document: shadowDocument) {
            #expect(offset == CGSize(width: 1, height: 2))
        } else {
            Issue.record("feDropShadow 应识别为投影")
        }
    }
}

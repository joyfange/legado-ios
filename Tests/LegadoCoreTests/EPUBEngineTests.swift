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

    // MARK: - 回归：章首页整页红字、卷首背景图页空白、封面 SVG、中文禁则

    /// 标题设了红色，后面的正文不能带颜色（绘制时用主题色）；漏了 # 的颜色值不生效。
    @Test func headingColorDoesNotLeakIntoFollowingParagraphs() {
        let html = """
        <html><head><style>
        h2 { color: #b50a02; font-size: 1em; margin: -0.5em auto 1.5em auto; }
        p { text-indent: 2em; }
        .note { color: ffab18; }
        span.g { color: #879238; }
        </style></head><body>
        <h2 class="head">第一章<br/><b></b></h2>
        <p>「叮铃铃~」</p><p>正文第二段，<span class="g">强调</span>之后的文字。</p><p class="note">注释。</p>
        </body></html>
        """
        let content = EPUBContentBuilder.build(html: html, path: "Text/A-1.xhtml", typesetting: EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520))
        let text = content.text as NSString
        #expect(content.text.hasPrefix("第一章\n"), "标题末尾的 <br/> 不产生空行")
        #expect(!content.text.contains("\u{2028}"))
        let foreground = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let titleColor = content.attributedString.attribute(foreground, at: 0, effectiveRange: nil)
        #expect(titleColor != nil, "标题保留书里的红色")
        for needle in ["叮铃铃", "正文第二段", "之后的文字", "注释"] {
            let location = text.range(of: needle).location
            #expect(location != NSNotFound)
            #expect(content.attributedString.attribute(foreground, at: location, effectiveRange: nil) == nil, "\(needle) 应使用主题文字颜色")
        }
        let emphasis = text.range(of: "强调").location
        #expect(content.attributedString.attribute(foreground, at: emphasis, effectiveRange: nil) != nil)
        // 标题是标题段落（分页时不单独留在页底）
        #expect(content.attributedString.attribute(EPUBAttribute.heading, at: 0, effectiveRange: nil) != nil)
    }

    /// 样式表开头有 @charset / @import 时第一条规则不能丢；@import 和 @font-face 能读出来。
    @Test func styleSheetKeepsFirstRuleAfterCharsetAndImport() {
        let sheet = EPUBStyleSheet.parse("""
        @charset "utf-8";
        @import url("fonts.css");
        /* 默认样式 */
        body { margin-left: 1%; text-align: justify; }
        @font-face { font-family: "方正中倩简体"; src: url("../Fonts/FZZQJT.TTF"); }
        @font-face { font-family: "zw"; src: local("Songti"), url(res:///system/fonts/zw.ttf); }
        h2 { color: #b50a02; }
        """)
        #expect(sheet.imports == ["fonts.css"])
        #expect(sheet.rules.contains { $0.chain.last?.tag == "body" })
        #expect(sheet.fontFaces.map(\.family) == ["方正中倩简体"])
        #expect(sheet.fontFaces.first?.sources == ["../Fonts/FZZQJT.TTF"])
        #expect(sheet.embeddedFonts(for: "\"DK-SONGTI\", \"方正中倩简体\", sans-serif").count == 1)
    }

    /// 封面：<svg width=100% height=100%><image xlink:href> 包在 div 里，按整页图片显示；
    /// 卷首图：body 上 background: url(...) + background-size: cover，没有文字 → 整页铺满。
    @Test func svgCoverAndBackgroundImagePagesBecomeFullPage() throws {
        let url = try makeEPUB(epub3: false, extraFiles: [
            ("OEBPS/Text/vol.xhtml", Data(#"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>第一部</title><link href="../Styles/book.css" rel="stylesheet" type="text/css"/></head><body class="head01"><h1 class="head" style="text-align: center;" title="第一部"><br/><b></b></h1></body></html>"#.utf8)),
            ("OEBPS/Text/svgcover.xhtml", Data(#"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Cover</title></head><body><div style="text-align: center; padding: 0pt; margin: 0pt;"><svg xmlns="http://www.w3.org/2000/svg" height="100%" preserveAspectRatio="xMidYMid meet" version="1.1" viewBox="0 0 64 96" width="100%" xmlns:xlink="http://www.w3.org/1999/xlink"><image width="64" height="96" xlink:href="../Images/cover.png"/></svg></div></body></html>"#.utf8))
        ])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let publication = try EPUBPublication(url: url)
        let typesetting = EPUBTypesetting(pageWidth: 320, pageHeight: 520)
        let volume = EPUBContentBuilder.build(html: try publication.text(at: "OEBPS/Text/vol.xhtml"), path: "OEBPS/Text/vol.xhtml",
                                              publication: publication, typesetting: typesetting)
        let volumeLayout = EPUBPaginator.layout(content: volume, typesetting: typesetting)
        #expect(volumeLayout.pages.count == 1)
        let background = try #require(volumeLayout.pages[0].fullPageImage)
        #expect(background.path == "OEBPS/Images/cover.png")
        #expect(background.fill)
        let cover = EPUBContentBuilder.build(html: try publication.text(at: "OEBPS/Text/svgcover.xhtml"), path: "OEBPS/Text/svgcover.xhtml",
                                             publication: publication, typesetting: typesetting)
        let coverLayout = EPUBPaginator.layout(content: cover, typesetting: typesetting)
        #expect(coverLayout.pages.count == 1)
        let image = try #require(coverLayout.pages[0].fullPageImage)
        #expect(image.path == "OEBPS/Images/cover.png")
        #expect(!image.fill)
    }

    /// 宽 45% 的 div 里宽 100% 的图片：图片宽是版心的 45%，不是整个版心。
    @Test func percentageImageWidthUsesContainingBlock() throws {
        let url = try makeEPUB(epub3: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let publication = try EPUBPublication(url: url)
        let html = """
        <html><head><style>div.NRXT { width: 45%; margin: 1em auto 1em; } img.NRXT { width: 100%; }</style></head>
        <body><div class="NRXT"><img class="NRXT" src="../Images/cover.png"/></div><h2>【内容简介】</h2><p>简介。</p></body></html>
        """
        let content = EPUBContentBuilder.build(html: html, path: "OEBPS/Text/NRJS.html", publication: publication,
                                               typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520))
        var images: [EPUBImageRun] = []
        content.attributedString.enumerateAttribute(EPUBAttribute.image, in: NSRange(location: 0, length: content.length)) { value, _, _ in
            if let run = value as? EPUBImageRun { images.append(run) }
        }
        let image = try #require(images.first)
        #expect(abs(image.size.width - 144) < 1)
        #expect(!image.fullPage)
    }

    /// 中文禁则：行首没有「，。、」」等结束标点，行尾没有「「（」等开始标点，「……」「——」不拆开；每个字都在某一行里。
    @Test func cjkLineBreakingFollowsKinsokuRules() {
        var body = ""
        for index in 0..<40 {
            body += "<p>第\(index)段，他说：「你好。」她答道：「好的，我知道了……真的——」（括号里的话）【标注】，、。继续写一些文字，让每一行都可能在标点附近断开。</p>"
        }
        let html = "<html><body>\(body)</body></html>"
        for width in [180.0, 203.0, 247.0, 301.0] {
            let typesetting = EPUBTypesetting(fontSize: 17, lineSpacing: 8, paragraphSpacing: 6, letterSpacing: 0, pageWidth: width, pageHeight: 400)
            let content = EPUBContentBuilder.build(html: html, path: "k.xhtml", typesetting: typesetting)
            let layout = EPUBPaginator.layout(content: content, typesetting: typesetting)
            let text = content.text as NSString
            var covered = 0
            for page in layout.pages {
                for line in page.lines {
                    #expect(line.range.location == covered || EPUBPaginator.isBlank(text, range: NSRange(location: covered, length: max(line.range.location - covered, 0))))
                    covered = NSMaxRange(line.range)
                    guard line.range.length > 0 else { continue }
                    let first = text.character(at: line.range.location)
                    #expect(!EPUBCJKRules.noLineStart.contains(first), "宽 \(width)：行首是 \(String(utf16CodeUnits: [first], count: 1))")
                    var lastIndex = NSMaxRange(line.range) - 1
                    while lastIndex > line.range.location, [0x0A, 0x20].contains(text.character(at: lastIndex)) { lastIndex -= 1 }
                    let last = text.character(at: lastIndex)
                    #expect(!EPUBCJKRules.noLineEnd.contains(last), "宽 \(width)：行尾是 \(String(utf16CodeUnits: [last], count: 1))")
                    let end = NSMaxRange(line.range)
                    #expect(!EPUBCJKRules.breakViolates(text, at: end) || text.character(at: end - 1) == 0x0A)
                }
            }
            #expect(covered >= content.length - 1)
        }
    }

    /// 标点挤压：相邻全角标点之间压掉半个字。
    @Test func adjacentFullWidthPunctuationIsCompressed() {
        let typesetting = EPUBTypesetting(fontSize: 20, letterSpacing: 0, pageWidth: 320, pageHeight: 520)
        let content = EPUBContentBuilder.build(html: "<p>心道：「终于来了。」好</p>", path: "p.xhtml", typesetting: typesetting)
        let text = content.text as NSString
        let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
        let colon = text.range(of: "：").location
        let period = text.range(of: "。").location
        #expect((content.attributedString.attribute(kernKey, at: colon, effectiveRange: nil) as? NSNumber)?.doubleValue == -10)
        #expect((content.attributedString.attribute(kernKey, at: period, effectiveRange: nil) as? NSNumber)?.doubleValue == -10)
        let plain = text.range(of: "道").location
        #expect(content.attributedString.attribute(kernKey, at: plain, effectiveRange: nil) == nil)
    }

    /// 孤行 / 寡行控制：页底不留段落的第一行（段落还没完），页首不出现段落单独剩下的最后一行。
    @Test func paginationAvoidsOrphansAndWidows() {
        var body = ""
        for index in 0..<50 {
            let repeatCount = 1 + (index * 7) % 5
            body += "<p>第\(index)段：" + String(repeating: "这是一段用来测试孤行和寡行控制的正文，", count: repeatCount) + "结束。</p>"
        }
        let html = "<html><body>\(body)</body></html>"
        for height in [300.0, 337.0, 401.0, 455.0] {
            let typesetting = EPUBTypesetting(fontSize: 17, lineSpacing: 8, paragraphSpacing: 6, letterSpacing: 0, pageWidth: 280, pageHeight: height)
            let content = EPUBContentBuilder.build(html: html, path: "o.xhtml", typesetting: typesetting)
            let layout = EPUBPaginator.layout(content: content, typesetting: typesetting)
            let text = content.text as NSString
            func paragraphStart(_ location: Int) -> Int {
                var start = location
                while start > 0, text.character(at: start - 1) != 0x0A { start -= 1 }
                return start
            }
            func endsParagraph(_ line: EPUBLaidLine) -> Bool {
                let end = NSMaxRange(line.range)
                return end >= text.length || text.character(at: end - 1) == 0x0A
            }
            var covered = 0
            for (index, page) in layout.pages.enumerated() {
                for line in page.lines {
                    #expect(line.range.location == covered || EPUBPaginator.isBlank(text, range: NSRange(location: covered, length: max(line.range.location - covered, 0))))
                    covered = NSMaxRange(line.range)
                }
                guard index < layout.pages.count - 1, let last = page.lines.last, page.lines.count > 1 else { continue }
                // 孤行
                #expect(!(last.range.location == paragraphStart(last.range.location) && !endsParagraph(last)), "高 \(height) 第 \(index) 页页底是孤行")
                // 寡行
                if let first = layout.pages[index + 1].lines.first, layout.pages[index + 1].lines.count > 1 {
                    #expect(!(first.range.location != paragraphStart(first.range.location) && endsParagraph(first)), "高 \(height) 第 \(index + 1) 页页首是寡行")
                }
            }
            #expect(covered >= content.length - 1)
        }
    }

    /// 替换净化 / 繁简转换逐个文字节点作用；阅读设置的对齐方式用于书里没写对齐的段落。
    @Test func textTransformAndPreferredAlignmentApply() {
        let transform = EPUBTextTransformer(key: "test") { $0.replacingOccurrences(of: "广告", with: "") }
        let typesetting = EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520, textAlignment: 0, textTransform: transform)
        let content = EPUBContentBuilder.build(html: "<h1>第一章广告</h1><p>正文<b>广告</b>继续。</p>", path: "t.xhtml", typesetting: typesetting)
        #expect(!content.text.contains("广告"))
        #expect(content.text.contains("正文继续。"))
        #expect(content.title == "第一章")
        let paragraph = content.attributedString.attribute(NSAttributedString.Key(kCTParagraphStyleAttributeName as String),
                                                           at: (content.text as NSString).range(of: "正文").location, effectiveRange: nil)
        var alignment = CTTextAlignment.natural
        _ = CTParagraphStyleGetValueForSpecifier(paragraph as! CTParagraphStyle, .alignment, MemoryLayout<CTTextAlignment>.size, &alignment)
        #expect(alignment == .left)
        let same = EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520, textAlignment: 0,
                                   textTransform: EPUBTextTransformer(key: "test") { $0 })
        #expect(same == typesetting, "处理器按 key 比较：同样的规则复用排版缓存")
    }

    /// 多看式弹出注释：章末的注释列表不排进正文，正文里的注释链接按注释处理（点了弹窗）。
    @Test func duokanFootnotesArePopupNotes() {
        let html = """
        <html><body><p>正文<sup><a class="duokan-footnote" href="#note1" id="ref1">[1]</a></sup>继续。</p>
        <ol class="duokan-footnote-content"><li class="duokan-footnote-item" id="note1"><p>注释内容在这里。</p></li></ol></body></html>
        """
        let content = EPUBContentBuilder.build(html: html, path: "Text/d.xhtml", typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520))
        #expect(!content.text.contains("注释内容"))
        let location = (content.text as NSString).range(of: "[1]").location
        let link = content.attributedString.attribute(EPUBAttribute.link, at: location, effectiveRange: nil) as? EPUBLinkTarget
        #expect(link?.isNoteRef == true)
        #expect(link?.fragment == "note1")
    }

    /// 书里的删除线、行内底色。
    @Test func lineThroughAndInlineBackgroundAreKept() {
        let html = "<html><head><style>.del { text-decoration: line-through; } .mark { background-color: #ffe066; }</style></head><body><p>甲<span class='del'>乙</span><span class='mark'>丙</span></p></body></html>"
        let content = EPUBContentBuilder.build(html: html, path: "s.xhtml", typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520))
        let text = content.text as NSString
        #expect(content.attributedString.attribute(EPUBAttribute.strike, at: text.range(of: "乙").location, effectiveRange: nil) != nil)
        #expect(content.attributedString.attribute(EPUBAttribute.background, at: text.range(of: "丙").location, effectiveRange: nil) != nil)
        #expect(content.attributedString.attribute(EPUBAttribute.strike, at: text.range(of: "甲").location, effectiveRange: nil) == nil)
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

    private func makeEPUB(epub3: Bool, extraFiles: [(String, Data)] = []) throws -> URL {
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
            ("OEBPS/Styles/book.css", Data("@charset \"utf-8\";\nh1.title { text-align: center; color: #b22222; } p { text-indent: 2em; margin: 0; } div.head { text-align: center; } img { width: 100%; } body.head01 { background: url(../Images/cover.png) no-repeat center; background-size: cover; }".utf8)),
            ("OEBPS/Images/cover.png", png)
        ] + extraFiles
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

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

    /// 原版排版的块级边框、底色、水平线、章节序号色块、页面背景图（阴间商人这类多看排版书）。
    @Test func blockBordersRulesAndPageBackgroundAreKept() throws {
        let css = """
        h3 { margin: 1em 0 3em; color: brown; padding: 15px 12px 1em 5px; border-style: none none dotted none; border-color: brown; border-width: 0px 0px 1px 0px; }
        .num { background-color: brown; border-radius: 2px; padding: 3px 0.5em; color: #FFF; font-size: small; }
        div.foot { border-top: 5px solid #0d1d3c; border-bottom: 5px solid #0d1d3c; margin: 20% 0 0 0; padding: 3px 0; }
        p.foot { border-top: 1px solid #0d1d3c; border-bottom: 1px solid #0d1d3c; padding: 7px 0; margin: 0; }
        .oval { padding: 5px; margin: 0px 10% 0px 0px; border: 1px solid #20F2f0; background-color: rgba(92,92,73,0.6); }
        hr { border: 0; background-color: #BEBEBE; height: 1.5px; }
        .line { border: dotted #A2906A; border-width: 1px 0 0 0; }
        .speci { background: #fff url(girl.png) no-repeat bottom right; background-size: auto 55%; }
        """
        let typesetting = EPUBTypesetting(pageWidth: 320, pageHeight: 520)
        let chapter = EPUBContentBuilder.build(
            html: "<html><head><style>\(css)</style></head><body><div><h3><span class=\"num\">第一章</span><br/> 绣花鞋</h3><p>正文。</p></div></body></html>",
            path: "c.xhtml", typesetting: typesetting)
        let text = chapter.text as NSString
        let string = chapter.attributedString
        // h3 的下边框：点线、褐色。
        let titleBoxes = try #require(string.attribute(EPUBAttribute.blocks, at: text.range(of: "绣花鞋").location, effectiveRange: nil) as? [EPUBBlockBox])
        let heading = try #require(titleBoxes.first { $0.bottom != nil })
        #expect(heading.bottom?.style == 2)
        #expect(heading.bottom?.color != nil)
        #expect(heading.top == nil)
        #expect(heading.range.location != NSNotFound)
        // 正文不在 h3 的盒子里。
        let bodyBoxes = string.attribute(EPUBAttribute.blocks, at: text.range(of: "正文").location, effectiveRange: nil) as? [EPUBBlockBox]
        #expect(bodyBoxes?.contains { $0 === heading } != true)
        // 章节序号：褐色块上的白字。
        let numberLocation = text.range(of: "第一章").location
        #expect(string.attribute(EPUBAttribute.background, at: numberLocation, effectiveRange: nil) != nil)
        #expect(string.attribute(EPUBAttribute.inlineBox, at: numberLocation, effectiveRange: nil) is EPUBInlineBox)
        let numberColor = string.attribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String), at: numberLocation, effectiveRange: nil)
        let components = try #require((numberColor.map { $0 as! CGColor })?.components)
        #expect(components[0] > 0.95 && components[1] > 0.95 && components[2] > 0.95)

        // 内容简介：外层 div 粗线包着 p 细线。
        let intro = EPUBContentBuilder.build(
            html: "<html><head><style>\(css)</style></head><body><div class=\"foot\"><p class=\"foot\">我是一个商人。</p></div></body></html>",
            path: "i.xhtml", typesetting: typesetting)
        let introBoxes = try #require(intro.attributedString.attribute(EPUBAttribute.blocks, at: 0, effectiveRange: nil) as? [EPUBBlockBox])
        #expect(introBoxes.count == 2)
        let widths = Set(introBoxes.compactMap { $0.top?.width })
        #expect(widths == [1, 5])
        let layout = EPUBPaginator.layout(content: intro, typesetting: typesetting)
        // 章首的上边距（20%）和两层上边框、内边距都留出来了。
        #expect((layout.pages.first?.lines.first?.baseline ?? 0) > 80)

        // 制作说明：半透明底框、点线 hr、页面背景图在右下角、高 55%。
        let notes = EPUBContentBuilder.build(
            html: "<html><head><style>\(css)</style></head><body class=\"speci\"><div class=\"oval\"><p>说明。</p><hr class=\"line\"/><p>注。</p><hr/></div></body></html>",
            path: "n.xhtml", typesetting: typesetting)
        let notesText = notes.text as NSString
        let oval = try #require((notes.attributedString.attribute(EPUBAttribute.blocks, at: 0, effectiveRange: nil) as? [EPUBBlockBox])?.first)
        #expect(oval.background?.alpha ?? 1 < 0.7)
        #expect(oval.leftSide != nil && oval.rightSide != nil)
        #expect(oval.right > 20)
        let rules = notesText.components(separatedBy: "\u{2015}\u{2015}\u{2015}").count - 1
        #expect(rules == 2)
        let firstRule = try #require(notes.attributedString.attribute(EPUBAttribute.rule, at: notesText.range(of: "\u{2015}").location, effectiveRange: nil) as? EPUBRule)
        #expect(firstRule.side.style == 2)
        let secondRuleLocation = notesText.range(of: "\u{2015}", options: .backwards).location
        let secondRule = try #require(notes.attributedString.attribute(EPUBAttribute.rule, at: secondRuleLocation, effectiveRange: nil) as? EPUBRule)
        #expect(secondRule.side.style == 0)
        #expect(abs(secondRule.side.width - 1.5) < 0.01)
        let background = try #require(notes.pageBackground)
        #expect(background.path.hasSuffix("girl.png"))
        #expect(background.alignX == 1 && background.alignY == 1)
        #expect(background.heightFraction.map { abs($0 - 0.55) < 0.001 } == true)
        #expect(background.widthFraction == nil)
        // 文字和以前一样（位置不受影响）：hr 仍是「―――」。
        #expect(notes.text.contains("说明。"))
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

    // MARK: - 替换净化、编辑正文、表格、矢量图、着重号、标题样式

    /// 替换净化在整章纯文字上匹配：规则能跨过 <b> 等格式标签，剩下的文字保留原来的格式；锚点跟着换算。
    @Test func replaceRulesMatchAcrossFormattingTagsAndKeepStyles() {
        let replacer = EPUBContentReplacer(rules: [
            EPUBContentReplacer.Rule(name: "广告", pattern: "本书由.{0,6}整理", replacement: "", isRegex: true, timeoutMilliseconds: 0),
            EPUBContentReplacer.Rule(name: "错字", pattern: "甲乙", replacement: "甲乙丙", isRegex: false, timeoutMilliseconds: 0)
        ], book: nil)
        let transform = EPUBTextTransformer(key: "r", node: nil, replacer: replacer)
        let html = "<p>本书由<b>某站</b>整理正文<b>加粗</b>甲乙</p><p id='after'>后一段</p>"
        let content = EPUBContentBuilder.build(html: html, path: "r.xhtml",
                                               typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520, textTransform: transform))
        let text = content.text as NSString
        #expect(!content.text.contains("本书由"))
        #expect(!content.text.contains("某站"))
        #expect(content.text.contains("正文加粗甲乙丙"))
        let bold = content.attributedString.attribute(NSAttributedString.Key(kCTFontAttributeName as String),
                                                      at: text.range(of: "加粗").location, effectiveRange: nil)
        #expect(CTFontGetSymbolicTraits(bold as! CTFont).contains(.traitBold), "替换后其余文字的格式不变")
        #expect(content.anchors["after"] == text.range(of: "后一段").location, "锚点换算到替换后的文字")
        // 原文偏移 ↔ 显示偏移
        let shown = text.range(of: "后一段").location
        let base = content.offsetMap.backward(shown)
        #expect(base > shown)
        #expect(content.offsetMap.forward(base) == shown)
        #expect(replacer.applyPlain("本书由某站整理标题") == "标题")
    }

    @Test func offsetMapRoundTripsAcrossPasses() {
        let map = EPUBOffsetMap(passes: [
            [EPUBOffsetMap.Edit(location: 2, oldLength: 3, newLength: 0), EPUBOffsetMap.Edit(location: 10, oldLength: 1, newLength: 4)],
            [EPUBOffsetMap.Edit(location: 0, oldLength: 0, newLength: 2)]
        ])
        // 第一轮：删掉 2..<5，把 10 换成 4 个字；第二轮：开头插入 2 个字。
        #expect(map.forward(0) == 2)
        #expect(map.forward(6) == 5)
        #expect(map.forward(12) == 2 + 12 - 3 + 3)
        for offset in [0, 1, 6, 9, 12, 20] { #expect(map.backward(map.forward(offset)) == offset) }
        #expect(EPUBOffsetMap().isIdentity)
    }

    /// 编辑正文：比出改动、套回带格式的文字，格式和图片保留；原文位置变了也能按前文找回。
    @Test func contentEditsApplyAsOverlayKeepingFormatting() {
        let html = "<p>第一段<b>粗体</b>文字。</p><p>第二段有错别子。</p><p><img src='x.png'/></p><p>第三段。</p>"
        let plain = EPUBContentBuilder.build(html: html, path: "e.xhtml", typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520))
        var edited = plain.text.replacingOccurrences(of: "错别子", with: "错别字")
        edited = edited.replacingOccurrences(of: "第三段。", with: "第三段，改过了。")
        let edits = EPUBTextDiff.edits(from: plain.text, to: edited)
        #expect(edits.count == 2)
        let transform = EPUBTextTransformer(key: "e1", node: nil, replacer: nil, edits: ["e.xhtml": [edits]])
        let content = EPUBContentBuilder.build(html: html, path: "e.xhtml",
                                               typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520, textTransform: transform))
        #expect(content.text == edited)
        let text = content.text as NSString
        let bold = content.attributedString.attribute(NSAttributedString.Key(kCTFontAttributeName as String),
                                                      at: text.range(of: "粗体").location, effectiveRange: nil)
        #expect(CTFontGetSymbolicTraits(bold as! CTFont).contains(.traitBold))
        #expect(content.text.contains("\u{FFFC}"), "图片还在")
        // 另一个 spine 不受影响。
        let other = EPUBContentBuilder.build(html: html, path: "other.xhtml",
                                             typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520, textTransform: transform))
        #expect(other.text == plain.text)
        // 前面加了文字（原文位置变了）：按前文找回改动。
        let shifted = EPUBTextEdit(location: 0, context: "第二段有", original: "错别子", replacement: "错别字")
        let string = NSMutableAttributedString(string: "新加的开头。第二段有错别子。")
        let pass = EPUBTextDiff.apply([shifted], to: string)
        #expect(string.string == "新加的开头。第二段有错别字。")
        #expect(pass.count == 1)
    }

    /// 表格：每行一个占位字符，单元格按列排好；放不下时按比例压缩；表格文字可以朗读。
    @Test func tablesBecomeGridRows() throws {
        let html = """
        <html><head><style>table { border: 1px solid #333; } td.num { background-color: #ffcc66; }</style></head><body>
        <p>表格前</p><table id="t"><caption>人物表</caption><tr><th>姓名</th><th>介绍</th></tr>
        <tr><td>甲</td><td>一段很长很长的介绍文字，会在单元格里自动换行，一段很长很长的介绍文字，会在单元格里自动换行。</td></tr>
        <tr><td class="num" colspan="2">合并的一行</td></tr></table><p>表格后</p></body></html>
        """
        let typesetting = EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520)
        let content = EPUBContentBuilder.build(html: html, path: "t.xhtml", typesetting: typesetting)
        var rows: [EPUBTableRow] = []
        content.attributedString.enumerateAttribute(EPUBAttribute.tableRow, in: NSRange(location: 0, length: content.length), options: []) { value, _, _ in
            if let row = value as? EPUBTableRow { rows.append(row) }
        }
        #expect(rows.count == 3)
        #expect(content.text.contains("人物表"))
        #expect(content.text.contains("表格前") && content.text.contains("表格后"))
        #expect(!content.text.contains("姓名"), "单元格的文字画在网格里")
        #expect(rows.allSatisfy { $0.bordered })
        #expect(rows[0].cells.count == 2 && rows[0].cells.allSatisfy(\.header))
        #expect(abs(rows[0].width - 320) < 0.5)
        #expect(rows[1].height > rows[0].height, "长单元格换行，行更高")
        #expect(rows[2].cells.count == 1 && abs(rows[2].cells[0].width - rows[2].width) < 0.5, "跨列单元格占满整行")
        #expect(rows[2].cells[0].background != nil)
        #expect(rows[1].plainText.hasPrefix("甲"))
        #expect(content.anchors["t"] != nil)
        let layout = EPUBPaginator.layout(content: content, typesetting: typesetting)
        #expect(!layout.pages.isEmpty)
    }

    /// 正文里直接写的 <svg>：当成图片，画得出来。
    @Test func inlineSVGIsRenderedAsImage() throws {
        let html = "<p>花饰：</p><svg xmlns='http://www.w3.org/2000/svg' width='120' height='40' viewBox='0 0 60 20'><path d='M0 10 C 10 0, 20 20, 30 10 S 50 0, 60 10' stroke='#a33' fill='none' stroke-width='2'/><circle cx='30' cy='10' r='4' fill='#a33'/></svg><p>后文</p>"
        let content = EPUBContentBuilder.build(html: html, path: "s.xhtml", typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520))
        var run: EPUBImageRun?
        content.attributedString.enumerateAttribute(EPUBAttribute.image, in: NSRange(location: 0, length: content.length), options: []) { value, _, _ in
            if let value = value as? EPUBImageRun { run = value }
        }
        let image = try #require(run)
        #expect(image.svgSource != nil)
        #expect(abs(image.size.width - 120) < 1 && abs(image.size.height - 40) < 1)
        let bitmap = try #require(EPUBSVGRenderer.render(image.svgSource!, maxPixel: 240))
        #expect(bitmap.width == 240 && bitmap.height == 80)
        // 画出来的不是空白。
        let data = try #require(bitmap.dataProvider?.data as Data?)
        #expect(data.contains { $0 != 0 })
        #expect(EPUBSVGRenderer.path(from: "M10 10 h 20 v 20 H 10 Z m 5 5 l 3 3 A 5 5 0 0 1 30 30") != nil)
    }

    /// CSS text-emphasis：每个字挂一个着重号注音；标点不加。
    @Test func textEmphasisAddsMarks() {
        let html = "<html><head><style>.em { text-emphasis: dot; text-emphasis-position: under; }</style></head><body><p>普通<span class='em'>着重，</span></p></body></html>"
        let content = EPUBContentBuilder.build(html: html, path: "m.xhtml", typesetting: EPUBTypesetting(pageWidth: 320, pageHeight: 520))
        let text = content.text as NSString
        let ruby = NSAttributedString.Key(kCTRubyAnnotationAttributeName as String)
        #expect(content.attributedString.attribute(ruby, at: text.range(of: "着").location, effectiveRange: nil) != nil)
        #expect(content.attributedString.attribute(ruby, at: text.range(of: "重").location, effectiveRange: nil) != nil)
        #expect(content.attributedString.attribute(ruby, at: text.range(of: "，").location, effectiveRange: nil) == nil)
        #expect(content.attributedString.attribute(ruby, at: text.range(of: "普").location, effectiveRange: nil) == nil)
    }

    /// 「章节标题样式」覆盖书里的标题：字号 = 正文字号 + 增量、颜色、对齐。
    @Test func headingStyleOverridesBookHeadings() {
        let html = "<html><head><style>h1 { font-size: 2em; color: #00aa00; text-align: right; }</style></head><body><h1>第一章</h1><p>正文。</p></body></html>"
        let heading = EPUBHeadingStyle(alignment: 1, sizeDelta: 6, bold: false, color: [0.8, 0.1, 0.1, 1], topSpacing: 12, bottomSpacing: 8)
        let content = EPUBContentBuilder.build(html: html, path: "h.xhtml",
                                               typesetting: EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520, headingStyle: heading))
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let font = content.attributedString.attribute(fontKey, at: 0, effectiveRange: nil) as! CTFont
        #expect(abs(CTFontGetSize(font) - 24) < 0.01)
        #expect(!CTFontGetSymbolicTraits(font).contains(.traitBold))
        let paragraph = content.attributedString.attribute(NSAttributedString.Key(kCTParagraphStyleAttributeName as String), at: 0, effectiveRange: nil)
        var alignment = CTTextAlignment.natural
        _ = CTParagraphStyleGetValueForSpecifier(paragraph as! CTParagraphStyle, .alignment, MemoryLayout<CTTextAlignment>.size, &alignment)
        #expect(alignment == .center)
        let color = content.attributedString.attribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String), at: 0, effectiveRange: nil)
        #expect(color != nil)
        // 不打开时按原书。
        let original = EPUBContentBuilder.build(html: html, path: "h.xhtml", typesetting: EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520))
        let originalFont = original.attributedString.attribute(fontKey, at: 0, effectiveRange: nil) as! CTFont
        #expect(abs(CTFontGetSize(originalFont) - 36) < 0.01)
    }

    /// 排版前的属性调整（高亮规则的字体字号）在分页前生效；文字不变。
    @Test func attributeTransformRunsBeforePagination() {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let transform = EPUBAttributeTransformer(key: "big") { string in
            let range = (string.string as NSString).range(of: "大字")
            guard range.location != NSNotFound else { return }
            string.addAttribute(fontKey, value: CTFontCreateWithName("Helvetica" as CFString, 40, nil), range: range)
        }
        let typesetting = EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520, attributeTransform: transform)
        let content = EPUBContentBuilder.build(html: "<p>普通大字普通</p>", path: "a.xhtml", typesetting: typesetting)
        let location = (content.text as NSString).range(of: "大字").location
        let font = content.attributedString.attribute(fontKey, at: location, effectiveRange: nil) as! CTFont
        #expect(abs(CTFontGetSize(font) - 40) < 0.01)
        #expect(typesetting != EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520), "调整参与排版缓存比较")
    }

    /// 逻辑属性 margin-inline-start 换成左边距。
    @Test func logicalMarginsMapToPhysical() {
        let html = "<html><head><style>p.q { margin-inline-start: 2em; }</style></head><body><p class='q'>缩进</p></body></html>"
        let content = EPUBContentBuilder.build(html: html, path: "l.xhtml", typesetting: EPUBTypesetting(fontSize: 18, pageWidth: 320, pageHeight: 520))
        let paragraph = content.attributedString.attribute(NSAttributedString.Key(kCTParagraphStyleAttributeName as String), at: 0, effectiveRange: nil)
        var head: CGFloat = 0
        _ = CTParagraphStyleGetValueForSpecifier(paragraph as! CTParagraphStyle, .headIndent, MemoryLayout<CGFloat>.size, &head)
        #expect(abs(head - 36) < 0.5)
    }

    /// 阅读位置带原文偏移；旧格式（没有 base）照常读。
    @Test func readingPositionKeepsBaseOffset() {
        let position = EPUBReadingPosition(spine: 2, offset: 40, base: 55)
        #expect(EPUBReadingPosition(json: position.json) == position)
        #expect(EPUBReadingPosition(json: #"{"engine":"native","spine":2,"offset":10}"#)?.base == nil)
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

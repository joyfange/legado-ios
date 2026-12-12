import CoreGraphics
import CoreText
import Foundation
@preconcurrency import PDFKit
import Testing
@testable import LegadoCore

/// PDF 文字层：固定页阅读器的全书搜索、朗读（墨卷）。
struct PDFTextLayerTests {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// 每个字符串一页；空字符串的页只画一个方块（像扫描页、插图页）。
    private func makePDF(at url: URL, pages: [String]) throws {
        var box = CGRect(x: 0, y: 0, width: 400, height: 300)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        for text in pages {
            context.beginPDFPage(nil)
            if text.isEmpty {
                context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
                context.fill(CGRect(x: 20, y: 20, width: 50, height: 50))
            } else {
                var y: CGFloat = 260
                for line in text.components(separatedBy: "\n") {
                    let attributes = [kCTFontAttributeName as NSAttributedString.Key: font]
                    let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: attributes))
                    context.textPosition = CGPoint(x: 20, y: y)
                    CTLineDraw(ctLine, context)
                    y -= 20
                }
            }
            context.endPDFPage()
        }
        context.closePDF()
    }

    @Test func readableTextJoinsWrappedLinesIntoParagraphs() {
        let raw = "第一章 开始\n  他走进房间，\n看见桌上有一封信。\n\n「你来了？」\nThe quick brown\nfox jumps."
        let text = LocalPDFArchive.readableText(raw)
        #expect(text == "第一章 开始他走进房间，看见桌上有一封信。\n「你来了？」\nThe quick brown fox jumps.")
        #expect(LocalPDFArchive.readableText("  \n \n") == "")
    }

    @Test func searchFindsMatchesAcrossPagesWithSnippets() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("文字.pdf")
        try makePDF(at: url, pages: ["Hello world", "", "The quick brown\nfox jumps over the quick dog."])
        let document = try LocalPDFArchive.openDocument(at: url)
        #expect(LocalPDFArchive.hasTextLayer(document))

        let hits = try LocalPDFArchive.search("QUICK", in: url)
        #expect(hits.map(\.page) == [2, 2])
        for hit in hits {
            let snippet = hit.snippet as NSString
            #expect(NSMaxRange(hit.match) <= snippet.length)
            #expect(snippet.substring(with: hit.match).lowercased() == "quick")
        }
        // 关键字跨了 PDF 的折行也找得到。
        #expect(try LocalPDFArchive.search("brown fox", in: url).count == 1)
        #expect(try LocalPDFArchive.search("   ", in: url).isEmpty)
        #expect(try LocalPDFArchive.search("quick", in: url, limit: 1).count == 1)
        #expect(LocalPDFArchive.pageText(at: url, page: 1)?.isEmpty == true)
        #expect(LocalPDFArchive.pageText(at: url, page: 0) == "Hello world")
        #expect(LocalPDFArchive.pageText(at: url, page: 9) == nil)
    }

    @Test func scannedPDFHasNoTextLayer() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("扫描.pdf")
        try makePDF(at: url, pages: ["", ""])
        #expect(!LocalPDFArchive.hasTextLayer(at: url))
        #expect(try LocalPDFArchive.search("a", in: url).isEmpty)
    }
}

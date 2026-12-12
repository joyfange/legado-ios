import CoreGraphics
import Foundation
import ImageIO
import Testing
import ZIPFoundation
@testable import LegadoCore

/// 固定页阅读器（漫画、PDF）复查时修的问题：目录跳转、页标题、解码尺寸、量图片尺寸。
struct FixedPageReviewFixTests {
    /// PDF 常见的情况：封面、前言不在书签里，第一个书签从第 4 页开始。
    private let pdfSections = [
        LocalFixedPageSection(title: "第一章", startPage: 3),
        LocalFixedPageSection(title: "第二章", startPage: 10),
        LocalFixedPageSection(title: "\u{2007}\u{2007}小节", startPage: 12)
    ]

    @Test func nextChapterBeforeFirstBookmarkGoesToFirstBookmark() {
        // 以前在封面上点「下一章」会跳过第一章直接到第二章。
        #expect(LocalFixedPageBook.nextSectionStart(after: 0, sections: pdfSections) == 3)
        #expect(LocalFixedPageBook.nextSectionStart(after: 3, sections: pdfSections) == 10)
        #expect(LocalFixedPageBook.nextSectionStart(after: 11, sections: pdfSections) == 12)
        #expect(LocalFixedPageBook.nextSectionStart(after: 12, sections: pdfSections) == nil)
        #expect(LocalFixedPageBook.nextSectionStart(after: 0, sections: []) == nil)
    }

    @Test func previousChapterReturnsToSectionStartFirst() {
        #expect(LocalFixedPageBook.previousSectionStart(before: 5, sections: pdfSections) == 3)
        #expect(LocalFixedPageBook.previousSectionStart(before: 3, sections: pdfSections) == nil)
        #expect(LocalFixedPageBook.previousSectionStart(before: 1, sections: pdfSections) == nil)
        #expect(LocalFixedPageBook.previousSectionStart(before: 10, sections: pdfSections) == 3)
        #expect(LocalFixedPageBook.previousSectionStart(before: 13, sections: pdfSections) == 12)
    }

    @Test func pagesBeforeFirstBookmarkBelongToNoSection() {
        #expect(LocalFixedPageBook.sectionIndex(forPage: 0, sections: pdfSections) == nil)
        #expect(LocalFixedPageBook.sectionIndex(forPage: 3, sections: pdfSections) == 0)
        #expect(LocalFixedPageBook.sectionIndex(forPage: 11, sections: pdfSections) == 1)
        #expect(LocalFixedPageBook.sectionIndex(forPage: 40, sections: pdfSections) == 2)
        #expect(LocalFixedPageBook.pageTitle(page: 1, kind: .pdf, sections: pdfSections) == "第 2 页")
        #expect(LocalFixedPageBook.pageTitle(page: 4, kind: .pdf, sections: pdfSections) == "第一章 · 第 5 页")
        #expect(LocalFixedPageBook.pageTitle(page: 12, kind: .pdf, sections: pdfSections) == "小节")
    }

    @Test func bookmarksOutOfPageOrderStillResolveToTheRightSection() {
        // 书签树里排在最后、却指向第 1 页的「封面」：以前之后的每一页都被算成「封面」。
        let sections = [
            LocalFixedPageSection(title: "正文", startPage: 2),
            LocalFixedPageSection(title: "附录", startPage: 8),
            LocalFixedPageSection(title: "封面", startPage: 0)
        ]
        #expect(LocalFixedPageBook.sectionIndex(forPage: 0, sections: sections) == 2)
        #expect(LocalFixedPageBook.sectionIndex(forPage: 5, sections: sections) == 0)
        #expect(LocalFixedPageBook.sectionIndex(forPage: 9, sections: sections) == 1)
        #expect(LocalFixedPageBook.pageTitle(page: 5, kind: .pdf, sections: sections) == "正文 · 第 6 页")
        #expect(LocalFixedPageBook.nextSectionStart(after: 0, sections: sections) == 2)
        #expect(LocalFixedPageBook.previousSectionStart(before: 2, sections: sections) == 0)
    }

    @Test func decodeSizeIsBoundedEvenWhenCroppingBorders() {
        // 1 万像素宽的扫描页，显示宽度 1170 像素：不裁边时缩到显示宽度。
        let plain = LocalFixedPageBook.decodeMaxPixelSize(pixelWidth: 10_000, pixelHeight: 14_000, wantedWidth: 1_170, cropBorders: false)
        #expect(plain == (1_170.0 * 14_000 / 10_000).rounded(.up))
        // 裁边：以前按原尺寸（1.4 万像素）解码，现在按显示宽度的 2.5 倍。
        let cropped = LocalFixedPageBook.decodeMaxPixelSize(pixelWidth: 10_000, pixelHeight: 14_000, wantedWidth: 1_170, cropBorders: true)
        #expect(cropped == (2_925.0 * 14_000 / 10_000).rounded(.up))
        #expect(cropped < 14_000)
        // 比显示宽度还窄的图、尺寸未知、显示宽度未知：按原尺寸。
        #expect(LocalFixedPageBook.decodeMaxPixelSize(pixelWidth: 800, pixelHeight: 20_000, wantedWidth: 1_170, cropBorders: false) == 20_000)
        #expect(LocalFixedPageBook.decodeMaxPixelSize(pixelWidth: 0, pixelHeight: 0, wantedWidth: 1_170, cropBorders: true) == 1)
        #expect(LocalFixedPageBook.decodeMaxPixelSize(pixelWidth: 3_000, pixelHeight: 2_000, wantedWidth: 0, cropBorders: true) == 3_000)
        // 横版宽图：最长边是宽。
        #expect(LocalFixedPageBook.decodeMaxPixelSize(pixelWidth: 4_000, pixelHeight: 1_000, wantedWidth: 1_000, cropBorders: false) == 1_000)
    }

    /// 杂点 PNG（压缩不了，几百 KB），测量尺寸时只读开头一小块。
    private func noisePNG(width: Int, height: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var seed: UInt32 = 12_345
        for index in bytes.indices {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            bytes[index] = UInt8(truncatingIfNeeded: seed >> 24)
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let image = try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// 写好就关掉（压缩包对象释放时才把内容写完）。
    private static func writeZip(at url: URL, path: String, data: Data) throws {
        let archive = try Archive(url: url, accessMode: .create)
        try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
            data.subdata(in: Int(position)..<Int(position) + size)
        }
    }

    @Test func pixelSizeOfLargeEntryIsReadFromItsHeader() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = try noisePNG(width: 320, height: 240)
        #expect(png.count > 128 * 1_024)
        let source = directory.appendingPathComponent("宽图.cbz")
        try Self.writeZip(at: source, path: "001.png", data: png)
        let reader = LocalMangaArchiveReader()
        let size = try await reader.imagePixelSize(entryPath: "001.png", in: source)
        #expect(size == CGSize(width: 320, height: 240))
        await reader.close()
    }
}

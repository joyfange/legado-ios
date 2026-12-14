// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Core/PDF/PDFPageRasterizer.swift; adapted for 墨卷 (Legado iOS). See THIRD_PARTY_NOTICES.md.

import CoreGraphics
@preconcurrency import PDFKit
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

// MARK: - PDF page rasterizer
//
// 把 PDF 的页面画成 `UIImage`，交给（和漫画共用的、按图片显示的）固定页阅读器。
// 全部在这个 actor 里做：`PDFDocument` / `CGPDFPage` 不是线程安全的，打开的文档在翻页之间一直留着。
// 绘制用 `CGPDFPage.getDrawingTransform`，它会处理页面自带的 /Rotate 和页框原点。
actor PDFPageRasterizer {
    static let shared = PDFPageRasterizer()

    /// 画好的页面，按文件 + 页码 + 尺寸 + 是否裁边缓存。3 倍屏一整页约 7 MB，限额大约是当前页和前后几页。
    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 8
        cache.totalCostLimit = 48 * 1_024 * 1_024
        return cache
    }()

    /// 每页内容区域（页面比例，左上角为原点），检测一次，各种宽度共用：放大重画时裁的区域和原来一模一样，页面不会跳。
    /// 存 nil 表示这页没有值得裁的边。
    private var contentRects: [String: CGRect?] = [:]

    /// 检测边框用的临时渲染宽度。
    private static let contentDetectionWidth: CGFloat = 800

    /// 只留正在读的那本：换书时放掉上一本。
    private var openPath: String?
    private var openDocument: PDFDocument?

    func pageCount(fileURL: URL) -> Int {
        document(for: fileURL)?.pageCount ?? 0
    }

    /// 文档自带的书签（从已经打开的文档读）。
    func sections(fileURL: URL) -> [LocalFixedPageSection] {
        guard let document = document(for: fileURL) else { return [] }
        return LocalPDFArchive.sections(in: document)
    }

    /// 每页显示时的宽高比（宽 / 高），「自动切分双页大图」判断横版页用。
    func aspectRatios(fileURL: URL) -> [CGFloat] {
        guard let document = document(for: fileURL) else { return [] }
        return (0..<document.pageCount).map { index in
            guard let pageRef = document.page(at: index)?.pageRef else { return 1 }
            let box = pageRef.getBoxRect(.cropBox)
            guard box.width > 0, box.height > 0 else { return 1 }
            let quarterTurned = abs(pageRef.rotationAngle) % 180 == 90
            return quarterTurned ? box.height / box.width : box.width / box.height
        }
    }

    func image(fileURL: URL, pageIndex: Int, targetWidth: CGFloat, scale: CGFloat, cropBorders: Bool = false) -> UIImage? {
        guard targetWidth > 0, scale > 0 else { return nil }
        let key = "\(fileURL.path)#\(pageIndex)@\(Int(targetWidth.rounded()))x\(scale)\(cropBorders ? "#crop" : "")" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        // 看的人已经不要了（翻走了、关掉了）：不画，画了也没人看。
        guard !Task.isCancelled else { return nil }
        guard let document = document(for: fileURL),
              pageIndex >= 0, pageIndex < document.pageCount, let page = document.page(at: pageIndex) else { return nil }
        let contentRect = cropBorders ? self.contentRect(of: page, fileURL: fileURL, pageIndex: pageIndex) : nil
        guard !Task.isCancelled else { return nil }
        guard let image = Self.renderPage(page, targetWidth: targetWidth, scale: scale, contentRect: contentRect) else { return nil }
        cache.setObject(image, forKey: key, cost: FixedPageImageLoader.byteCost(of: image))
        return image
    }

    // MARK: 文字层（墨卷：搜索、朗读）

    /// 这本 PDF 有没有文字层（扫描版只有图片，不能搜索、朗读）。
    func hasTextLayer(fileURL: URL) -> Bool {
        guard let document = document(for: fileURL) else { return false }
        return LocalPDFArchive.hasTextLayer(document)
    }

    /// 全书搜索（在这个 actor 里读打开的文档；调用的任务取消时停下）。
    func search(_ query: String, fileURL: URL, limit: Int = 300) -> [LocalPDFArchive.SearchHit] {
        guard let document = document(for: fileURL) else { return [] }
        return LocalPDFArchive.search(query, in: document, limit: limit)
    }

    /// 一页整理成段落的文字（朗读用）；这一页没有文字时为空字符串。
    func pageText(fileURL: URL, page: Int) -> String? {
        guard let document = document(for: fileURL), page >= 0, page < document.pageCount else { return nil }
        return LocalPDFArchive.readableText(document.page(at: page)?.string ?? "")
    }

    /// 关掉阅读器时放掉画好的页面和打开的文档。
    func purge() {
        cache.removeAllObjects()
        contentRects.removeAll()
        openPath = nil
        openDocument = nil
    }

    private func document(for fileURL: URL) -> PDFDocument? {
        if openPath == fileURL.path, let openDocument { return openDocument }
        guard let document = try? LocalPDFArchive.openDocument(at: fileURL) else { return nil }
        cache.removeAllObjects()
        contentRects.removeAll()
        openPath = fileURL.path
        openDocument = document
        return document
    }

    private func contentRect(of page: PDFPage, fileURL: URL, pageIndex: Int) -> CGRect? {
        let key = "\(fileURL.path)#\(pageIndex)"
        if let known = contentRects[key] { return known }
        guard let probe = Self.renderPage(page, targetWidth: Self.contentDetectionWidth, scale: 1),
              let pixels = probe.cgImage else { return nil }
        let width = CGFloat(pixels.width)
        let height = CGFloat(pixels.height)
        let detected = FixedPageCropBorders.contentRect(in: pixels).map {
            CGRect(x: $0.minX / width, y: $0.minY / height, width: $0.width / width, height: $0.height / height)
        }
        contentRects[key] = detected
        return detected
    }

    /// 把一页画成 `targetWidth` 点宽、每点 `scale` 像素的图片。有 `contentRect`（页面比例，左上角为原点）时只画那一块，放大到 `targetWidth`。
    nonisolated static func renderPage(_ page: PDFPage, targetWidth: CGFloat, scale: CGFloat, contentRect: CGRect? = nil) -> UIImage? {
        guard let pageRef = page.pageRef else { return nil }
        let box = pageRef.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let quarterTurned = abs(pageRef.rotationAngle) % 180 == 90
        let displayWidth = quarterTurned ? box.height : box.width
        let displayHeight = quarterTurned ? box.width : box.height

        // 整页按这个宽度排，保留的区域正好是 `targetWidth` 宽。
        let pageWidth = contentRect.map { targetWidth / $0.width } ?? targetWidth
        let pageSize = CGSize(width: pageWidth, height: (pageWidth * displayHeight / displayWidth).rounded())
        let size = contentRect.map { CGSize(width: targetWidth, height: (pageSize.height * $0.height).rounded()) } ?? pageSize
        guard size.width > 0, size.height > 0 else { return nil }

        // getDrawingTransform 只会缩小：给它不大于页面的矩形，其余的放大在这里做。
        let upscale = max(1, pageSize.width / displayWidth)
        // 很细长的页（长条图、收据）放大后高度没有上限：按总像素和高度限一次，超了就每点少画几个像素
        // （图片的点尺寸不变，显示位置不变，只是没那么清楚），不会一页就要几百 MB。
        let pixelScale = CGFloat(LocalFixedPageBook.cappedRasterScale(pointWidth: Double(size.width),
                                                                 pointHeight: Double(size.height),
                                                                 scale: Double(scale)))
        guard pixelScale > 0 else { return nil }
        let pixelWidth = Int((size.width * pixelScale).rounded())
        let pixelHeight = Int((size.height * pixelScale).rounded())
        guard pixelWidth > 0, pixelHeight > 0,
              let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        // PDF 没有自己的背景，纸是白的。
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.interpolationQuality = .high
        // Core Graphics 的原点在左下角，和 PDF 一样，不用翻转。
        context.scaleBy(x: pixelScale, y: pixelScale)
        if let contentRect {
            context.translateBy(x: -contentRect.minX * pageSize.width,
                                y: -(pageSize.height - contentRect.maxY * pageSize.height))
        }
        context.scaleBy(x: upscale, y: upscale)
        let rect = CGRect(origin: .zero, size: CGSize(width: pageSize.width / upscale, height: pageSize.height / upscale))
        context.concatenate(pageRef.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(pageRef)
        guard let image = context.makeImage() else { return nil }
        return UIImage(cgImage: image, scale: pixelScale, orientation: .up)
    }
}

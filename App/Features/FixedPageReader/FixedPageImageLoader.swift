// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Core/Comic/FixedPageImageLoader.swift, FixedPageCropBordersProcessor.swift (adapted from Aidoku's
// CropBordersProcessor) and FixedPageSplitProcessor.swift; adapted for 墨卷 (Legado iOS): Nuke is replaced by
// an ImageIO downsampling decoder and an in-memory cache. See THIRD_PARTY_NOTICES.md.

import ImageIO
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

// MARK: - Fixed page image loading
//
// 按页面来源分发：漫画页从压缩包读出数据后在后台按显示宽度缩小解码（大图不整张解码），
// PDF 页由 `PDFPageRasterizer` 按需画出。解码后的图片放在内存缓存里，翻回来时直接显示。

enum FixedPageImageLoader {
    /// 按需画出的一页最宽多少像素。放大后会重画而不是拉伸；没有上限时 3 倍屏放大 5 倍要 65 MB 的位图。
    static let maxRasterPixelWidth: CGFloat = 2000

    /// 解码后的漫画页。NSCache 本身线程安全。
    nonisolated(unsafe) private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 60
        let memory = ProcessInfo.processInfo.physicalMemory
        cache.totalCostLimit = Int(min(UInt64(256 * 1_024 * 1_024), memory / 8))
        return cache
    }()

    /// 正在进行的加载，同一页只加载一次（显示和预加载同时要时）。
    @MainActor private static var inFlight: [String: Task<UIImage?, Never>] = [:]

    private static func cacheKey(for page: FixedPage, targetWidth: CGFloat, renderScale: CGFloat, cropBorders: Bool) -> String {
        switch page.renderSource {
        case .archiveImage(let archiveURL, let entryPath):
            return "comic:\(archiveURL.path)#\(entryPath)@\(Int(targetWidth.rounded()))x\(renderScale)\(cropBorders ? "#crop" : "")"
        case .pdf(let fileURL, let pageIndex):
            return "pdf:\(fileURL.path)#\(pageIndex)@\(Int(targetWidth.rounded()))x\(renderScale)\(cropBorders ? "#crop" : "")"
        }
    }

    /// `renderScale`：每点多少像素（显示这一页的屏幕的缩放）。PDF 按它画，1 倍时文字也清楚；
    /// 放大时 `FixedPagePageViewController` 用更大的宽度重画。
    @MainActor
    static func loadImage(for page: FixedPage, targetWidth: CGFloat, renderScale: CGFloat, cropBorders: Bool = false) async -> UIImage? {
        let scale = renderScale > 0 ? renderScale : UIScreen.main.scale
        let key = cacheKey(for: page, targetWidth: targetWidth, renderScale: scale, cropBorders: cropBorders)
        if let cached = cache.object(forKey: key as NSString) { return displayedImage(cached, for: page) }
        let task: Task<UIImage?, Never>
        if let running = inFlight[key] {
            task = running
        } else {
            let source = page.renderSource
            task = Task.detached(priority: .userInitiated) {
                await Self.produceImage(source: source, targetWidth: targetWidth, scale: scale, cropBorders: cropBorders)
            }
            inFlight[key] = task
        }
        // 看的人取消了（翻走了、单元格复用了）也让它做完，结果照样进缓存，翻回来时直接用。
        let image = await task.value
        if inFlight[key] == task { inFlight[key] = nil }
        guard let image else { return nil }
        // PDF 页由 `PDFPageRasterizer` 自己缓存（每页好几 MB），这里只缓存漫画页。
        if !page.renderSource.isRasterizedOnDemand {
            cache.setObject(image, forKey: key as NSString, cost: byteCost(of: image))
        }
        if Task.isCancelled { return nil }
        return displayedImage(image, for: page)
    }

    /// 已经解码在内存里的页面，给马上要显示它的视图用；要加载时返回 nil（再调 `loadImage`）。
    @MainActor
    static func cachedImage(for page: FixedPage, targetWidth: CGFloat, renderScale: CGFloat, cropBorders: Bool = false) -> UIImage? {
        let scale = renderScale > 0 ? renderScale : UIScreen.main.scale
        guard !page.renderSource.isRasterizedOnDemand else { return nil }
        let key = cacheKey(for: page, targetWidth: targetWidth, renderScale: scale, cropBorders: cropBorders)
        guard let image = cache.object(forKey: key as NSString) else { return nil }
        return displayedImage(image, for: page)
    }

    /// 提前加载接下来的几页，和显示时要的是同一个版本（宽度、裁边、缩放都是缓存键的一部分）。
    /// 一页一页按顺序来，不和正在看的那页抢资源。
    @MainActor
    static func prefetch(_ pages: [FixedPage], targetWidth: CGFloat, renderScale: CGFloat, cropBorders: Bool) {
        let pending = pages.filter {
            $0.renderSource.isRasterizedOnDemand
                || cachedImage(for: $0, targetWidth: targetWidth, renderScale: renderScale, cropBorders: cropBorders) == nil
        }
        guard !pending.isEmpty else { return }
        Task(priority: .utility) { @MainActor in
            for page in pending {
                _ = await loadImage(for: page, targetWidth: targetWidth, renderScale: renderScale, cropBorders: cropBorders)
            }
        }
    }

    /// 关掉阅读器时放掉解码好的页面。
    @MainActor
    static func purge() {
        cache.removeAllObjects()
    }

    private static func produceImage(source: FixedPageRenderSource, targetWidth: CGFloat, scale: CGFloat, cropBorders: Bool) async -> UIImage? {
        switch source {
        case .archiveImage(let archiveURL, let entryPath):
            guard let data = try? await LocalMangaArchiveReader.shared.data(entryPath: entryPath, in: archiveURL) else { return nil }
            return decode(data, targetWidth: targetWidth, scale: scale, cropBorders: cropBorders)
        case .pdf(let fileURL, let pageIndex):
            return await PDFPageRasterizer.shared.image(fileURL: fileURL, pageIndex: pageIndex, targetWidth: targetWidth,
                                                        scale: scale, cropBorders: cropBorders)
        }
    }

    /// 解码一张图：先裁掉留白边框（开启时），再缩小到显示宽度（不放大）。用 ImageIO 缩略图解码，大图不会整张解出来。
    nonisolated static func decode(_ data: Data, targetWidth: CGFloat, scale: CGFloat, cropBorders: Bool) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        var pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if orientation >= 5 { swap(&pixelWidth, &pixelHeight) }
        let wantedWidth = targetWidth > 0 ? Double(targetWidth * scale) : 0
        var cgImage: CGImage?
        if cropBorders || wantedWidth <= 0 || pixelWidth <= 0 || pixelHeight <= 0 || pixelWidth <= wantedWidth {
            // 不用缩小（或要先裁边再缩）：按原尺寸解码（带方向）。
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(pixelWidth, pixelHeight, 1)
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            let longSide = max(wantedWidth, (wantedWidth * pixelHeight / pixelWidth).rounded(.up))
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: longSide
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        guard var decoded = cgImage else { return nil }
        if cropBorders, let rect = FixedPageCropBorders.contentRect(in: decoded), let cropped = decoded.cropping(to: rect) {
            decoded = cropped
        }
        if cropBorders, wantedWidth > 0, Double(decoded.width) > wantedWidth {
            decoded = resized(decoded, width: wantedWidth) ?? decoded
        }
        return UIImage(cgImage: decoded, scale: scale, orientation: .up)
    }

    private nonisolated static func resized(_ image: CGImage, width: Double) -> CGImage? {
        let height = max(1, (width * Double(image.height) / Double(image.width)).rounded())
        let size = CGSize(width: width.rounded(), height: height)
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return context.makeImage()
    }

    /// 「自动切分双页大图」时这一页显示的那一半，或整张图。
    private static func displayedImage(_ image: UIImage, for page: FixedPage) -> UIImage {
        guard let side = page.subPageSide else { return image }
        return FixedPageSplitProcessor.cropHalf(from: image, side: side)
    }

    nonisolated static func byteCost(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 0 }
        return cgImage.bytesPerRow * cgImage.height
    }
}

// MARK: - Crop borders (Aidoku CropBordersProcessor)
//
// 找出漫画扫描页四周的白边、黑边并裁掉，让画面占满屏幕。

enum FixedPageCropBorders {
    private static let whiteThreshold: UInt8 = 0xEA
    private static let blackThreshold: UInt8 = 0x15
    private static let downscale: CGFloat = 0.4

    /// 值得保留的区域（像素坐标，左上角为原点）；没有值得裁的边框时为 nil。
    nonisolated static func contentRect(in cgImage: CGImage) -> CGRect? {
        let origW = CGFloat(cgImage.width)
        let origH = CGFloat(cgImage.height)
        guard origW > 10, origH > 10 else { return nil }
        let width = max(50, Int(origW * downscale))
        let height = max(50, Int(origH * downscale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let raw = context.data else { return nil }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let data = raw.assumingMemoryBound(to: UInt8.self)

        var lowX = width
        var lowY = height
        var highX = -1
        var highY = -1
        // 位图内存的第一行是图片的最上面一行。
        for y in 0..<height {
            for x in 0..<width {
                let index = (width * y + x) * 4
                let r = data[index], g = data[index + 1], b = data[index + 2], a = data[index + 3]
                if a == 0 { continue }
                if r > whiteThreshold && g > whiteThreshold && b > whiteThreshold { continue }
                if r < blackThreshold && g < blackThreshold && b < blackThreshold { continue }
                if x < lowX { lowX = x }
                if x > highX { highX = x }
                if y < lowY { lowY = y }
                if y > highY { highY = y }
            }
        }
        guard highX >= lowX, highY >= lowY else { return nil }
        let scaleX = CGFloat(width) / origW
        let scaleY = CGFloat(height) / origH
        let cropX = max(0, (CGFloat(lowX) / scaleX).rounded())
        let cropY = max(0, (CGFloat(lowY) / scaleY).rounded())
        let cropW = min(origW - cropX, (CGFloat(highX - lowX + 1) / scaleX).rounded())
        let cropH = min(origH - cropY, (CGFloat(highY - lowY + 1) / scaleY).rounded())
        let rect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        // 至少裁掉一点（> 1%），也不能一下裁掉超过 60%。
        guard (origW - rect.width > origW * 0.01 || origH - rect.height > origH * 0.01),
              rect.width > origW * 0.4, rect.height > origH * 0.4 else { return nil }
        return rect
    }
}

// MARK: - Split wide images (Aidoku splitWideImages)

enum FixedPageSplitProcessor {
    /// 横版、像跨页的双页大图。
    static func isWideImage(_ image: UIImage) -> Bool {
        guard image.size.height > 0 else { return false }
        return (image.size.width / image.size.height) >= 1.15
    }

    /// 宽图的左半或右半。
    static func cropHalf(from image: UIImage, side: FixedPage.SubPageSide) -> UIImage {
        guard let cgImage = image.cgImage else { return image }
        let totalW = CGFloat(cgImage.width)
        let totalH = CGFloat(cgImage.height)
        let halfW = floor(totalW / 2)
        let cropRect: CGRect
        switch side {
        case .left: cropRect = CGRect(x: 0, y: 0, width: halfW, height: totalH)
        case .right: cropRect = CGRect(x: halfW, y: 0, width: totalW - halfW, height: totalH)
        }
        guard let cropped = cgImage.cropping(to: cropRect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
}

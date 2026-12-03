import Foundation
import ImageIO
import SwiftUI
import UIKit

enum EPUBInlineImages {
    // MARK: 解码（带缓存，排版时同步取）

    nonisolated(unsafe) private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 24
        return cache
    }()

    static func image(at url: URL, maxPixel: CGFloat = 2_048) -> UIImage? {
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cg)
        cache.setObject(image, forKey: key)
        return image
    }

    /// 图片在正文里的显示大小：宽不超过正文宽度，高不超过一页，保持比例；小图不放大超过 2 倍。
    static func displaySize(for image: UIImage, box: CGSize) -> CGSize {
        let width = max(box.width, 40), height = max(box.height, 40)
        let pixel = image.size
        guard pixel.width > 0, pixel.height > 0 else { return CGSize(width: width, height: width) }
        let natural = CGSize(width: pixel.width / 2, height: pixel.height / 2)
        var scale = min(width / pixel.width, height / pixel.height)
        // 很小的装饰图（分隔花纹等）不要拉满整行。
        if natural.width * 2 < width && natural.height * 2 < height { scale = min(scale, 1) }
        return CGSize(width: floor(pixel.width * scale), height: floor(pixel.height * scale))
    }
}

/// 轻点正文里的图片：全屏查看，双指缩放、双击放大，下滑或点「完成」关闭。
struct ReaderImagePreview: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image = EPUBInlineImages.image(at: url, maxPixel: 4_096) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(MagnificationGesture()
                        .onChanged { scale = min(max(lastScale * $0, 1), 5) }
                        .onEnded { _ in
                            lastScale = scale
                            if scale <= 1 { withAnimation(.spring()) { offset = .zero; lastOffset = .zero } }
                        })
                    .simultaneousGesture(DragGesture()
                        .onChanged { value in
                            if scale > 1 {
                                offset = CGSize(width: lastOffset.width + value.translation.width,
                                                height: lastOffset.height + value.translation.height)
                            } else {
                                offset = CGSize(width: 0, height: max(value.translation.height, 0))
                            }
                        }
                        .onEnded { value in
                            if scale <= 1 {
                                if value.translation.height > 120 { dismiss() } else { withAnimation(.spring()) { offset = .zero } }
                            } else { lastOffset = offset }
                        })
                    .onTapGesture(count: 2) {
                        withAnimation(.spring()) {
                            if scale > 1 { scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero }
                            else { scale = 2.5; lastScale = 2.5 }
                        }
                    }
                    .accessibilityLabel("书籍插图")
            } else {
                Text("图片无法显示").foregroundStyle(.white.opacity(0.7))
            }
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(.trailing, 18)
            .padding(.top, 8)
            .accessibilityLabel("关闭")
        }
        .statusBarHidden(true)
    }
}

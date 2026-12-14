// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader),
// Modules/Core/Comic/MangaChapter.swift (FixedPage), Modules/Features/FixedPageReader/FixedPageReadingMode.swift,
// FixedPageReaderConfiguration.swift, FixedPageTargetWidth.swift, and the fixed-page settings of
// Targets/Yuedu/SharedApp/GlobalSettings.swift and Modules/Services/LibraryStore/BookReaderSettingsStore.swift;
// adapted for 墨卷 (Legado iOS). See THIRD_PARTY_NOTICES.md.

import Foundation
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

// MARK: - Fixed page model
//
// 固定页阅读器的一页：本地漫画压缩包里的一张图，或 PDF 的一页（按需画成图片）。

enum FixedPageRenderSource: Equatable, Sendable {
    /// 本地漫画压缩包（.cbz / .zip）里的一张图，直接从压缩包读（`LocalMangaArchiveReader`）。
    case archiveImage(archiveURL: URL, entryPath: String)
    /// PDF 的一页，由 `PDFPageRasterizer` 按需画出。
    case pdf(fileURL: URL, pageIndex: Int)

    /// 由我们自己画出来的页面（PDF），放大后可以重画得更清楚；图片页只有它自己的像素。
    var isRasterizedOnDemand: Bool {
        switch self {
        case .pdf: return true
        case .archiveImage: return false
        }
    }
}

struct FixedPage: Identifiable, Equatable, Sendable {
    enum SubPageSide: String, Codable, Equatable, Sendable {
        case left
        case right
    }

    /// 全书页码（从 0 开始）。
    let id: Int
    var renderSource: FixedPageRenderSource
    /// 「自动切分双页大图」：只显示宽图的左半或右半。
    var subPageSide: SubPageSide? = nil
    /// 横版的宽图（宽高比 ≥ 1.15，像跨页的双页大图），只在打开「自动切分双页大图」时检测。
    var isWide = false
}

// MARK: - Reading mode (Aidoku ReadingMode)

enum FixedPageReadingMode: Int, CaseIterable, Codable, Sendable {
    case rtl = 1       // 从右到左翻页（日漫）
    case ltr = 2       // 从左到右翻页
    case vertical = 3  // 上下翻页
    case webtoon = 4   // 条漫：连续上下滚动

    var localizedName: String {
        switch self {
        case .rtl: return "从右到左"
        case .ltr: return "从左到右"
        case .vertical: return "上下翻页"
        case .webtoon: return "条漫"
        }
    }

    var iconName: String {
        switch self {
        case .rtl: return "arrow.left"
        case .ltr: return "arrow.right"
        case .vertical: return "arrow.up.arrow.down"
        case .webtoon: return "arrow.down"
        }
    }
}

// MARK: - Configuration

struct FixedPageReaderConfiguration: Equatable, Codable, Sendable {
    enum Layout: String, Codable, Sendable {
        case paged
        case continuousVerticalScroll
    }

    enum NavigationAxis: String, Codable, Sendable {
        case horizontal
        case vertical
    }

    enum Progression: String, Codable, Sendable {
        case rightToLeft
        case leftToRight
        case topToBottom
        case verticalScroll
    }

    enum FitMode: String, Codable, Sendable {
        case fitPage
        case fitWidth
    }

    enum PageSpreadLayout: String, Codable, CaseIterable, Sendable {
        case single
        case double
        case auto
    }

    var mode: FixedPageReadingMode
    var layout: Layout
    var navigationAxis: NavigationAxis
    var progression: Progression
    var fitMode: FitMode
    var pageSpacing: CGFloat
    var isZoomEnabled: Bool

    // Aidoku 的进阶功能
    var pageSpreadLayout: PageSpreadLayout
    var pageOffset: Bool
    var splitWideImages: Bool
    var cropBorders: Bool
    var pillarbox: Bool
    var pillarboxAmount: CGFloat
    var autoScrollSpeed: Int
    var isLiveTextEnabled: Bool

    init(
        mode: FixedPageReadingMode,
        layout: Layout,
        navigationAxis: NavigationAxis,
        progression: Progression,
        fitMode: FitMode,
        pageSpacing: CGFloat,
        isZoomEnabled: Bool,
        pageSpreadLayout: PageSpreadLayout = .single,
        pageOffset: Bool = false,
        splitWideImages: Bool = false,
        cropBorders: Bool = false,
        pillarbox: Bool = false,
        pillarboxAmount: CGFloat = 0.75,
        autoScrollSpeed: Int = 3,
        isLiveTextEnabled: Bool = false
    ) {
        self.mode = mode
        self.layout = layout
        self.navigationAxis = navigationAxis
        self.progression = progression
        self.fitMode = fitMode
        self.pageSpacing = pageSpacing
        self.isZoomEnabled = isZoomEnabled
        self.pageSpreadLayout = pageSpreadLayout
        self.pageOffset = pageOffset
        self.splitWideImages = splitWideImages
        self.cropBorders = cropBorders
        self.pillarbox = pillarbox
        self.pillarboxAmount = pillarboxAmount
        self.autoScrollSpeed = autoScrollSpeed
        self.isLiveTextEnabled = isLiveTextEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case mode, layout, navigationAxis, progression, fitMode, pageSpacing, isZoomEnabled
        case pageSpreadLayout, pageOffset, splitWideImages, cropBorders, pillarbox, pillarboxAmount
        case autoScrollSpeed, isLiveTextEnabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decode(FixedPageReadingMode.self, forKey: .mode)
        layout = try container.decode(Layout.self, forKey: .layout)
        navigationAxis = try container.decode(NavigationAxis.self, forKey: .navigationAxis)
        progression = try container.decode(Progression.self, forKey: .progression)
        fitMode = try container.decode(FitMode.self, forKey: .fitMode)
        pageSpacing = try container.decode(CGFloat.self, forKey: .pageSpacing)
        isZoomEnabled = try container.decode(Bool.self, forKey: .isZoomEnabled)
        pageSpreadLayout = try container.decodeIfPresent(PageSpreadLayout.self, forKey: .pageSpreadLayout) ?? .single
        pageOffset = try container.decodeIfPresent(Bool.self, forKey: .pageOffset) ?? false
        splitWideImages = try container.decodeIfPresent(Bool.self, forKey: .splitWideImages) ?? false
        cropBorders = try container.decodeIfPresent(Bool.self, forKey: .cropBorders) ?? false
        pillarbox = try container.decodeIfPresent(Bool.self, forKey: .pillarbox) ?? false
        pillarboxAmount = try container.decodeIfPresent(CGFloat.self, forKey: .pillarboxAmount) ?? 0.75
        autoScrollSpeed = try container.decodeIfPresent(Int.self, forKey: .autoScrollSpeed) ?? 3
        isLiveTextEnabled = try container.decodeIfPresent(Bool.self, forKey: .isLiveTextEnabled) ?? false
    }

    /// 速度滑杆的范围。10 大约每秒 480 点，已经比能看清的快了。
    static let autoScrollSpeedRange: ClosedRange<Int> = 1...10

    static func recommendedDefault(for mode: FixedPageReadingMode) -> FixedPageReaderConfiguration {
        mode.recommendedConfiguration
    }
}

extension FixedPageReadingMode {
    var recommendedConfiguration: FixedPageReaderConfiguration {
        switch self {
        case .rtl:
            return FixedPageReaderConfiguration(mode: self, layout: .paged, navigationAxis: .horizontal,
                                                progression: .rightToLeft, fitMode: .fitPage, pageSpacing: 8, isZoomEnabled: true)
        case .ltr:
            return FixedPageReaderConfiguration(mode: self, layout: .paged, navigationAxis: .horizontal,
                                                progression: .leftToRight, fitMode: .fitPage, pageSpacing: 8, isZoomEnabled: true)
        case .vertical:
            return FixedPageReaderConfiguration(mode: self, layout: .paged, navigationAxis: .vertical,
                                                progression: .topToBottom, fitMode: .fitPage, pageSpacing: 8, isZoomEnabled: true)
        case .webtoon:
            return FixedPageReaderConfiguration(mode: self, layout: .continuousVerticalScroll, navigationAxis: .vertical,
                                                progression: .verticalScroll, fitMode: .fitWidth, pageSpacing: 0, isZoomEnabled: true)
        }
    }
}

/// 页面解码用的宽度：阅读器自己视图的宽度，随视图变化（分屏、旋转）。按引用共享，模式阅读器创建页面时读当时的宽度。
/// 第一次布局前是 0，图片加载器把 0 当成「不缩小」。
@MainActor
final class FixedPageTargetWidth {
    var value: CGFloat = 0
}

// MARK: - Settings

enum FixedPageAutoScrollButtonPosition: String, CaseIterable, Sendable {
    case left
    case right
}

/// 固定页阅读器的全局设置（所有书共用），存在 UserDefaults。
enum FixedPageGlobalSettings {
    private static let doubleTapKey = "fixedPage.doubleTapToZoom"
    private static let mangaDefaultModeKey = "fixedPage.mangaDefaultMode"
    private static let pdfDefaultModeKey = "fixedPage.pdfDefaultMode"
    private static let autoScrollButtonKey = "fixedPage.autoScrollButton"
    private static let autoScrollButtonPositionKey = "fixedPage.autoScrollButtonPosition"
    private static let tapBothSidesKey = "fixedPage.tapBothSidesNextPage"
    static let customTapZonesKey = "fixedPage.customTapZones"
    static let tapZoneActionsKey = "fixedPage.tapZoneActions"

    /// 双击放大。默认开启；关闭后点一下立即翻页或呼出菜单（不用等第二下），双指缩放照常。
    static var doubleTapToZoom: Bool {
        get { UserDefaults.standard.object(forKey: doubleTapKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: doubleTapKey) }
    }

    /// 漫画默认模式：还没单独选过阅读模式的漫画用这个模式打开。默认从右到左（和 Yuedu 一样）。
    static var mangaDefaultMode: FixedPageReadingMode {
        get { FixedPageReadingMode(rawValue: UserDefaults.standard.integer(forKey: mangaDefaultModeKey)) ?? .rtl }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: mangaDefaultModeKey) }
    }

    /// PDF 默认模式：还没单独选过阅读模式的 PDF 用这个模式打开。默认从左到右（横排文字的 PDF 更顺手）。
    static var pdfDefaultMode: FixedPageReadingMode {
        get { FixedPageReadingMode(rawValue: UserDefaults.standard.integer(forKey: pdfDefaultModeKey)) ?? .ltr }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: pdfDefaultModeKey) }
    }

    /// 条漫模式的自动滚动按钮。默认关闭。
    static var autoScrollButton: Bool {
        get { UserDefaults.standard.bool(forKey: autoScrollButtonKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoScrollButtonKey) }
    }

    static var autoScrollButtonPosition: FixedPageAutoScrollButtonPosition {
        get { FixedPageAutoScrollButtonPosition(rawValue: UserDefaults.standard.string(forKey: autoScrollButtonPositionKey) ?? "") ?? .right }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: autoScrollButtonPositionKey) }
    }

    /// 自定义点击区域打开时九个格子的动作（`FixedPageTapZones`）；没打开时为 nil（用默认九宫格或「点两侧都翻下一页」）。
    static func customTapZoneActions(isRTL: Bool) -> [Int]? {
        guard UserDefaults.standard.bool(forKey: customTapZonesKey) else { return nil }
        return FixedPageTapZones.actions(from: UserDefaults.standard.string(forKey: tapZoneActionsKey), isRTL: isRTL)
    }

    /// 点左右两侧都翻到下一页（中间呼出菜单）。默认关闭：按方向分左右翻页。
    static var tapBothSidesNextPage: Bool {
        get { UserDefaults.standard.bool(forKey: tapBothSidesKey) }
        set { UserDefaults.standard.set(newValue, forKey: tapBothSidesKey) }
    }
}

/// 每本书自己的阅读模式和开关，按书库里的文件名存（应用更新后沙盒路径会变，文件名不变）。
enum FixedPageBookSettingsStore {
    /// 键在 LegadoCore 里定义：删书、改名时书库那边也要清理 / 改名（`LocalBookArtifacts`）。
    private static func key(for bookURL: String) -> String {
        LocalBookArtifacts.fixedPageConfigurationKey(forBookURL: bookURL)
    }

    static func configuration(for bookURL: String) -> FixedPageReaderConfiguration? {
        guard let data = UserDefaults.standard.data(forKey: key(for: bookURL)) else { return nil }
        return try? JSONDecoder().decode(FixedPageReaderConfiguration.self, from: data)
    }

    static func hasConfiguration(for bookURL: String) -> Bool {
        configuration(for: bookURL) != nil
    }

    static func setConfiguration(_ configuration: FixedPageReaderConfiguration, for bookURL: String) {
        guard let data = try? JSONEncoder().encode(configuration) else { return }
        UserDefaults.standard.set(data, forKey: key(for: bookURL))
    }

    static func removeConfiguration(for bookURL: String) {
        UserDefaults.standard.removeObject(forKey: key(for: bookURL))
    }

    /// 打开这本书用的设置：它自己的；没选过时漫画用「漫画默认模式」，PDF 用「PDF 默认模式」。
    static func effectiveConfiguration(for bookURL: String, isManga: Bool) -> FixedPageReaderConfiguration {
        configuration(for: bookURL)
            ?? (isManga ? FixedPageGlobalSettings.mangaDefaultMode : FixedPageGlobalSettings.pdfDefaultMode).recommendedConfiguration
    }
}

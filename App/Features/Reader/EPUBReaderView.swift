import SwiftUI
import UIKit

/// 本地 EPUB 的正文区：自研 CoreText 引擎（不再使用 Readium / WebView）。
/// 上下工具栏、目录、设置、主题仍是阅读页那一套；页眉页脚画在每一页里，随页面一起翻动。
struct EPUBOriginalPane: UIViewControllerRepresentable {
    let book: Book
    let chapters: [BookChapter]
    let initialIndex: Int
    let requestedIndex: Int
    let style: EPUBPaneStyle
    let bridge: EPUBPaneBridge
    let isMenuShown: () -> Bool
    let onMenu: (Bool) -> Void
    let onChapter: (Int) -> Void
    let onImage: (URL) -> Void
    let onSave: (BookChapter, String) -> Void
    var clickActions: () -> [Int] = { [2, 0, 1, 2, 0, 1, 2, 1, 1] }
    var onAction: (Int) -> Void = { _ in }
    var onPage: (Int, Int, Double) -> Void = { _, _, _ in }
    /// 「上滑退出阅读」（按页翻的模式）。
    var onSwipeUp: (() -> Void)? = nil
    /// 正则高亮：一个 spine 的文字 → 高亮范围。
    var decorations: ((String) -> [EPUBDecorationSpan])? = nil
    /// 长按正文：按住的词、所在段落（弹出「替换文字」）。
    var onLongPressText: ((String, String) -> Void)? = nil
    /// 引擎的轻提示（编辑正文的修改找不到原位置等）。
    var onNotice: ((String) -> Void)? = nil

    final class Coordinator {
        var lastRequested = -1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> EPUBNativeReaderController {
        var start = EPUBReadingPosition(json: bridge.locatorJSON)
        if start == nil, !bridge.ignoresSavedLocation, book.durChapterIndex == initialIndex {
            start = EPUBReadingPosition(json: book.readConfig?.epubLocation)
        }
        let controller = EPUBNativeReaderController(book: book, chapters: chapters, initialIndex: initialIndex,
                                                    startPosition: start, style: style)
        wire(controller)
        bridge.reader = controller
        bridge.lastChapterIndex = requestedIndex
        context.coordinator.lastRequested = requestedIndex
        return controller
    }

    func updateUIViewController(_ controller: EPUBNativeReaderController, context: Context) {
        wire(controller)
        controller.apply(style)
        if requestedIndex != context.coordinator.lastRequested {
            context.coordinator.lastRequested = requestedIndex
            // 目录、上一章 / 下一章：阅读页换了章节，这里跟着跳过去。
            if requestedIndex != controller.currentBookChapter?.index {
                bridge.lastChapterIndex = requestedIndex
                controller.go(toChapter: requestedIndex)
            }
        }
    }

    static func dismantleUIViewController(_ controller: EPUBNativeReaderController, coordinator: Coordinator) {
        controller.onLocation = { _, _, _, _, _ in }
    }

    private func wire(_ controller: EPUBNativeReaderController) {
        controller.isMenuShown = isMenuShown
        controller.onMenu = onMenu
        controller.onImage = onImage
        controller.onAction = onAction
        controller.clickActions = clickActions
        controller.onSwipeUp = onSwipeUp
        controller.decorationProvider = decorations
        controller.onLongPressText = onLongPressText
        controller.onNotice = onNotice
        let bridge = bridge
        let onSave = onSave
        let onChapter = onChapter
        let onPage = onPage
        controller.onLocation = { position, chapter, page, total, fraction in
            let json = position.json
            bridge.locatorJSON = json
            bridge.chapter = chapter
            // 回调可能发生在界面布局过程中：下一轮再改阅读页的状态。
            Task { @MainActor in
                onPage(page, total, fraction)
                guard let chapter else { return }
                // 翻页时不立刻写书架（每写一次书架都要刷新）：换章时、停下 2 秒后再存。
                bridge.saveTask?.cancel()
                if chapter.index != bridge.lastChapterIndex {
                    bridge.lastChapterIndex = chapter.index
                    onSave(chapter, json)
                    onChapter(chapter.index)
                } else {
                    bridge.saveTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard !Task.isCancelled else { return }
                        onSave(chapter, json)
                    }
                }
            }
        }
    }
}

/// 阅读页的设置（字体、字号、字重、行距、段距、对齐、边距、主题、翻页方式、页眉页脚、文字处理）换算成 EPUB 引擎的设置。
struct EPUBPaneStyle: Equatable {
    var fontSize: Double = 18
    var fontName: String?
    var boldText = false
    /// 字重「细体」。
    var lightText = false
    var lineSpacing: Double = 12
    var paragraphSpacing: Double = 2
    var letterSpacing: Double = 0
    var indentEm: Double = 2
    /// 书里没写对齐方式时的对齐：0 左对齐、1 两端对齐、2 居中。
    var textAlignment = 1
    var publisherStyles = true
    var vertical = false
    var paddingLeft: Double = 16
    var paddingRight: Double = 16
    var paddingTop: Double = 6
    var paddingBottom: Double = 6
    var pageAnimation = 0
    var showsHeader = true
    var showsFooter = true
    var backgroundColor: UIColor = .white
    var textColor: UIColor = .black
    var backgroundImage: UIImage?
    /// 页眉页脚组件（和文字阅读页同一套设置）。
    var tips = EPUBTipConfiguration()
    /// 页眉 / 页脚四边边距（阅读设置「页眉页脚边距」）。
    var headerPadding = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
    var footerPadding = UIEdgeInsets(top: 6, left: 16, bottom: 6, right: 16)
    /// 文字底线：0 关闭、1 实线、2 虚线。
    var underlineMode = 0
    /// 替换净化 + 繁简转换。
    var textTransform: EPUBTextTransformer?
    /// 正则高亮规则的版本（规则或明暗变了要重新计算高亮）。
    var highlightKey = ""
    /// 「上滑退出阅读」。
    var swipeUpExit = false
    /// 「章节标题样式」用在 EPUB 标题上（阅读设置里打开「EPUB 标题使用这里的样式」时）。
    var headingStyle: EPUBHeadingStyle?
    /// 正则高亮规则里的字体 / 字号 / 字重（分页前生效）。
    var fontTransform: EPUBAttributeTransformer?
    /// 从右往左翻页（日文竖排书）：左边轻点 / 向右滑是下一页。
    var rightToLeft = false

    /// 改了要重新分页的设置。
    var typesettingKey: String {
        "\(fontSize)|\(fontName ?? "")|\(boldText)|\(lightText)|\(lineSpacing)|\(paragraphSpacing)|\(letterSpacing)|\(indentEm)|\(textAlignment)|\(publisherStyles)|\(vertical)|\(textTransform?.key ?? "")|\(String(describing: headingStyle))|\(fontTransform?.key ?? "")"
    }

    /// 改了正文区大小的设置。
    var chromeKey: String {
        "\(paddingLeft)|\(paddingRight)|\(paddingTop)|\(paddingBottom)|\(showsHeader)|\(showsFooter)|\(headerPadding)|\(footerPadding)|\(tips.font.lineHeight)"
    }

    /// 只改颜色、页眉页脚内容、底线、高亮：重画就行，不用重新分页。
    var appearanceKey: String {
        "\(backgroundColor.description)|\(textColor.description)|\(underlineMode)|\(highlightKey)"
    }
}

/// 每本 EPUB 自己的排版方向：书里声明了竖排（writing-mode: vertical-rl）或从右往左翻页
/// （spine page-progression-direction="rtl"）时，第一次打开就按书的声明；用户在这本书里改过竖排 / 翻页方向，
/// 就一直按用户改的。没有声明的书跟着阅读设置里的全局开关。
enum EPUBBookDirection {
    struct Record: Codable, Equatable {
        /// nil：这本书没有声明，用全局设置。
        var vertical: Bool?
        var rightToLeft: Bool?
    }

    private static let key = "epubBookDirections"

    static func record(bookUrl: String) -> Record? {
        guard let data = UserDefaults.standard.data(forKey: key),
              let all = try? JSONDecoder().decode([String: Record].self, from: data) else { return nil }
        return all[bookUrl]
    }

    static func save(_ record: Record, bookUrl: String) {
        var all: [String: Record] = [:]
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: Record].self, from: data) { all = decoded }
        all[bookUrl] = record
        if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: key) }
    }

    /// 书里声明的方向变成这本书的初始记录（没声明的项留 nil，跟全局设置）。
    static func initialRecord(_ declared: EPUBDeclaredDirection?) -> Record {
        Record(vertical: declared?.vertical == true ? true : nil, rightToLeft: declared?.rightToLeft == true ? true : nil)
    }
}

/// 正文区和阅读页之间的传话筒（不触发界面刷新）：当前位置、待保存的进度、引擎本身。
final class EPUBPaneBridge: @unchecked Sendable {
    weak var reader: EPUBNativeReaderController?
    var locatorJSON: String?
    var chapter: BookChapter?
    var lastChapterIndex = -1
    /// 从别的阅读方式切过来时不用上次存的位置，从当前章开始。
    var ignoresSavedLocation = false
    var saveTask: Task<Void, Never>?

    @MainActor var chapterProgression: Double { reader?.chapterProgression ?? 0 }

    @MainActor func flush(_ save: (BookChapter, String) -> Void) {
        saveTask?.cancel()
        if let chapter, let locatorJSON { save(chapter, locatorJSON) }
    }
}

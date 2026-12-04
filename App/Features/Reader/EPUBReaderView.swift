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

/// 阅读页的设置（字体、字号、行距、段距、边距、主题、翻页方式）换算成 EPUB 引擎的设置。
struct EPUBPaneStyle: Equatable {
    var fontSize: Double = 18
    var fontName: String?
    var boldText = false
    var lineSpacing: Double = 12
    var paragraphSpacing: Double = 2
    var letterSpacing: Double = 0
    var indentEm: Double = 2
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

    /// 改了要重新分页的设置。
    var typesettingKey: String {
        "\(fontSize)|\(fontName ?? "")|\(boldText)|\(lineSpacing)|\(paragraphSpacing)|\(letterSpacing)|\(indentEm)|\(publisherStyles)|\(vertical)"
    }

    /// 改了正文区大小的设置。
    var chromeKey: String {
        "\(paddingLeft)|\(paddingRight)|\(paddingTop)|\(paddingBottom)|\(showsHeader)|\(showsFooter)"
    }

    /// 只改颜色：重画就行，不用重新分页。
    var appearanceKey: String {
        "\(backgroundColor.description)|\(textColor.description)"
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

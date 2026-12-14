import SwiftUI
import UIKit

final class ReaderLayoutTextView: UITextView {
    var onLayout: ((UITextView) -> Void)?
    /// 自己创建的 TextKit 1 文本存储：文本视图只持有文本容器，存储要由这里强引用。
    private var ownedTextStorage: NSTextStorage?

    /// TextKit 1 文本视图，排版器是正则高亮用的 ReaderHighlightLayoutManager（没有高亮时与系统排版器一致）。
    /// 与系统默认一样：容器宽度跟随视图，高度不限。
    static func makeTextKit1() -> ReaderLayoutTextView {
        let storage = NSTextStorage()
        let manager = ReaderHighlightLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        manager.addTextContainer(container)
        let view = ReaderLayoutTextView(frame: .zero, textContainer: container)
        view.ownedTextStorage = storage
        return view
    }
    /// 选中文字后编辑菜单里的「替换」（iOS 15 走 UIMenuController）。
    var onReplaceSelection: (() -> Void)?

    @objc func readerReplaceSelection(_ sender: Any?) { onReplaceSelection?() }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(readerReplaceSelection(_:)) {
            return onReplaceSelection != nil && selectedRange.length > 0
        }
        return super.canPerformAction(action, withSender: sender)
    }
    private var reportedSize = CGSize.zero
    private var reportedContentSize = CGSize.zero

    // MARK: 选区贴着字
    // 系统按整行行高画选区（行距、段距都算进去），选中的底色比字高出一大截、往下拖一截。
    // 这里把每一块选区和光标收成这一行字本身的高度（字体的上沿到下沿），和参考应用一样正好包住文字。

    private final class GlyphSelectionRect: UITextSelectionRect {
        private let base: UITextSelectionRect
        private let tight: CGRect
        init(base: UITextSelectionRect, rect: CGRect) {
            self.base = base
            self.tight = rect
            super.init()
        }
        override var rect: CGRect { tight }
        override var writingDirection: NSWritingDirection { base.writingDirection }
        override var containsStart: Bool { base.containsStart }
        override var containsEnd: Bool { base.containsEnd }
        override var isVertical: Bool { base.isVertical }
    }

    override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        super.selectionRects(for: range).map { item in
            guard let rect = glyphBox(for: item.rect) else { return item }
            return GlyphSelectionRect(base: item, rect: rect)
        }
    }

    override func caretRect(for position: UITextPosition) -> CGRect {
        let rect = super.caretRect(for: position)
        return glyphBox(for: rect) ?? rect
    }

    /// 一块选区（视图坐标）所在那一行字的上沿、下沿；算不出来时返回 nil（用系统的）。
    private func glyphBox(for rect: CGRect) -> CGRect? {
        guard !rect.isNull, !rect.isInfinite, rect.height > 2, textStorage.length > 0 else { return nil }
        let inset = textContainerInset
        let manager = layoutManager
        let point = CGPoint(x: rect.midX - inset.left, y: rect.midY - inset.top)
        let glyph = manager.glyphIndex(for: point, in: textContainer)
        guard glyph < manager.numberOfGlyphs else { return nil }
        let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        guard fragment.minY - 1 <= point.y, point.y <= fragment.maxY + 1 else { return nil }
        let baseline = fragment.minY + manager.location(forGlyphAt: glyph).y
        let character = min(manager.characterIndexForGlyph(at: glyph), textStorage.length - 1)
        let glyphFont = textStorage.attribute(.font, at: character, effectiveRange: nil) as? UIFont ?? self.font ?? .systemFont(ofSize: 17)
        let top = baseline - glyphFont.ascender
        let bottom = baseline - glyphFont.descender
        guard bottom - top > 2, bottom - top <= rect.height + 1 else { return nil }
        return CGRect(x: rect.minX, y: top + inset.top, width: rect.width, height: bottom - top)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0,
              bounds.size != reportedSize || contentSize != reportedContentSize else { return }
        reportedSize = bounds.size
        reportedContentSize = contentSize
        onLayout?(self)
    }
}

/// Keeps every line fragment inside one page band in paged mode. A page
/// occupies `stride` points of the text container; only the first `band`
/// points of it are visible between the top and bottom paddings. A line that
/// would cross the band's end (or that starts in the gap) is moved to the
/// beginning of the next page, so a page never shows half a line.
final class ReaderPageBreaker: NSObject, @unchecked Sendable {
    var stride: CGFloat = 0
    var band: CGFloat = 0
    /// Test hook: final line origin -> line bottom the breaker measured.
    var trace: [CGFloat: CGFloat]?

    var isEnabled: Bool { stride > 1 && band > 1 }

    /// Pure geometry used by the layout delegate and unit tests. Returns the
    /// adjusted origin for a line whose top is `minY` and whose glyphs end at
    /// `glyphBottom`.
    static func adjustedLineOrigin(minY: CGFloat, glyphBottom: CGFloat, stride: CGFloat, band: CGFloat) -> CGFloat {
        guard stride > 1, band > 1 else { return minY }
        let page = floor((minY + 0.01) / stride)
        let bandStart = page * stride
        let bandEnd = bandStart + band
        let lineHeight = glyphBottom - minY
        if minY >= bandEnd - 0.01 {
            return bandStart + stride
        }
        if glyphBottom > bandEnd + 0.01, lineHeight <= band, minY > bandStart + 0.01 {
            return bandStart + stride
        }
        return minY
    }
}

extension ReaderPageBreaker: NSLayoutManagerDelegate {
    nonisolated func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<CGRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<CGRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        let stride = self.stride
        let band = self.band
        guard stride > 1, band > 1 else { return false }
        let rect = lineFragmentRect.pointee
        // The deepest descender of every font on the line (substituted CJK
        // fonts included), plus a small safety margin for rounding in the
        // final glyph placement, decides where the line really ends.
        var descent: CGFloat = 0
        var lineSpacing: CGFloat = 0
        if let storage = layoutManager.textStorage, storage.length > 0 {
            let characters = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let range = NSIntersectionRange(characters, NSRange(location: 0, length: storage.length))
            storage.enumerateAttribute(.font, in: range, options: []) { value, _, _ in
                if let font = value as? UIFont { descent = max(descent, abs(font.descender)) }
            }
            if range.length > 0,
               let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle {
                lineSpacing = style.lineSpacing
            }
        }
        // Take the deeper of the baseline-based and used-rect-based bottoms
        // so a line is never cut whichever metric TextKit applies later.
        let safetyMargin: CGFloat = 2
        let usedBottom = max(0, lineFragmentUsedRect.pointee.height - lineSpacing)
        let baselineBottom = descent > 0 ? baselineOffset.pointee + descent : 0
        let glyphBottom = rect.minY + max(usedBottom, baselineBottom) + safetyMargin
        let origin = ReaderPageBreaker.adjustedLineOrigin(
            minY: rect.minY, glyphBottom: glyphBottom, stride: stride, band: band
        )
        trace?[origin] = origin + (glyphBottom - rect.minY)
        guard origin != rect.minY else { return false }
        let delta = origin - rect.minY
        lineFragmentRect.pointee.origin.y += delta
        lineFragmentUsedRect.pointee.origin.y += delta
        return true
    }
}

struct ReaderTextView: UIViewRepresentable {
    let text: String
    let title: String
    let previousTitle: String?
    let previousText: String
    let isPreviousReady: Bool
    let continuationTitle: String?
    let continuationText: String
    let isContinuationReady: Bool
    let isVolume: Bool
    let fontSize: Double
    let fontPath: String
    let letterSpacing: Double
    let lineSpacing: Double
    let paragraphSpacing: Double
    let paragraphIndent: String
    let paddingLeft: Double
    let paddingRight: Double
    let paddingTop: Double
    let paddingBottom: Double
    let headerInset: Double
    let footerInset: Double
    let fontWeight: Int
    let titleMode: Int
    let titleSize: Double
    let titleTopSpacing: Double
    let titleBottomSpacing: Double
    let underlineMode: Int
    let isSelectable: Bool
    let fullJustify: Bool
    let pageAnimation: Int
    let isEInkMode: Bool
    let clickActions: [Int]
    let backgroundColor: UIColor
    let foregroundColor: UIColor
    let requestedPosition: Int
    let jumpPosition: Int?
    let renderRevision: Int
    @Binding var readerPosition: Int
    @Binding var pageRanges: [NSRange]
    @Binding var currentPage: Int
    @Binding var totalPages: Int
    let isAutoReading: Bool
    let isAutoReadPaused: Bool
    let isLoadingNextChapter: Bool
    let secondsPerScreen: Double
    let onReachedEnd: (Int) -> Void
    let onReachedStart: (Int) -> Void
    let onEnteredPrevious: (Int) -> Void
    let onEnteredContinuation: (Int) -> Void
    let onDeferredRender: () -> Void
    let onCancelNextLoading: () -> Void
    let onPageChanged: () -> Void
    let onTapAction: (Int) -> Void
    /// Chapter title colour; nil follows the body text colour.
    var titleColor: UIColor? = nil
    /// Chapter titles are bold by default so they stand out from the body.
    var titleBold: Bool = true
    /// Bumped by the reader for every page turn that crosses a chapter;
    /// the direction (1 next, -1 previous) picks the slide direction.
    var chapterTurnToken: Int = 0
    /// 改变时带翻页动画翻到本章第 `pageJumpTarget` 页（0 起），用于页眉页脚编辑的「首页 / 正文」。
    var pageJumpToken: Int = 0
    var pageJumpTarget: Int = 0
    var chapterTurnDirection: Int = 0
    /// Opens a 段评 page or an illustration tapped inside the text.
    var onOpenLink: ((URL) -> Void)? = nil
    var showsReviewBubbles: Bool = true
    var reviewBubbleStyle: Int = 0
    var reviewBubbleAccent: Bool = false
    var reviewBubbleImageRevision: Int = 0
    /// 长按正文：回传按住处的词语和所在段落，用于快速新建净化（替换）规则。
    var onLongPressText: ((ReaderTextPick) -> Void)? = nil
    /// 正则高亮规则的版本：规则改了就重新排版。
    var highlightRevision: Int = 0
    /// 段落间空行（0～3 行）：用段后间距实现，不改正文内容，阅读位置不变。
    var paragraphBlankLines: Int = 0
    /// 正文居中对齐（优先于两端对齐）。
    var centerText: Bool = false
    /// 翻页模式下上滑退出阅读；为 nil 时不响应。
    var onSwipeUp: (() -> Void)? = nil
    /// 翻页模式下下拉加入书签；为 nil 时不响应。
    var onSwipeDown: (() -> Void)? = nil
    /// 朗读高亮：正在朗读的段落（本章正文里的 UTF-16 范围）和高亮色；nil 不高亮。
    var speechHighlight: NSRange? = nil
    var speechHighlightColor: UIColor? = nil
    /// 章节标题样式（预设 / 设计器 / 模板）的版本：改了就重新排版。
    var titleStyleRevision: Int = 0

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UITextView {
        // Pagination uses NSLayoutManager. Start in TextKit 1 rather than
        // switching a TextKit 2 view after its content size has been computed.
        // 正则高亮的自绘排版器在创建文本视图之前就装好：自己建 TextKit 1 三件套再用
        // init(frame:textContainer:) 创建。不能事后对系统文本视图调用 replaceLayoutManager——
        // 文本视图内部仍引用被换掉（随即释放）的旧排版器，打开书就会闪退。
        LegadoCrashLog.mark("正文视图创建")
        let view = ReaderLayoutTextView.makeTextKit1()
        view.onLayout = { [weak coordinator = context.coordinator] view in
            coordinator?.updatePageBreaker(in: view)
            coordinator?.alignPagedContent(in: view)
            coordinator?.restorePendingPositionIfNeeded(in: view)
            coordinator?.reportPage(in: view)
            coordinator?.reportPageRanges(in: view)
        }
        view.onReplaceSelection = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.replaceSelection(in: view)
        }
        view.accessibilityIdentifier = "reader.text"
        // 打开书时先不显示正文：等排好版、跳到上次读到的那一页、位置稳定下来再浮出来。
        // 之前一排好就显示，跳到阅读位置的过程（先停在别处、再滑到正确的页）都被看见，内容从下往上窜、顶部跳几下。
        view.alpha = 0
        let effectivePageAnimation = isEInkMode ? 4 : pageAnimation
        view.backgroundColor = backgroundColor
        view.isOpaque = backgroundColor != .clear
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = false
        view.alwaysBounceVertical = effectivePageAnimation == 3
        view.isScrollEnabled = true
        view.panGestureRecognizer.isEnabled = effectivePageAnimation == 3
        view.textContainer.lineFragmentPadding = 4
        view.layoutManager.allowsNonContiguousLayout = false
        view.layoutManager.delegate = context.coordinator.pageBreaker
        view.showsVerticalScrollIndicator = false
        view.isPagingEnabled = effectivePageAnimation != 3
        view.decelerationRate = effectivePageAnimation == 3 ? .normal : .fast
        context.coordinator.installDisplayLink(for: view)
        context.coordinator.installGestures(on: view)
        context.coordinator.updateInteractionMode(on: view, isScrollMode: effectivePageAnimation == 3)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        let viewportSizeChanged = view.bounds.size != .zero
            && context.coordinator.lastViewportSize != view.bounds.size
        if viewportSizeChanged {
            context.coordinator.lastViewportSize = view.bounds.size
        }
        let effectivePageAnimation = isEInkMode ? 4 : pageAnimation
        let isSelectingText = context.coordinator.isSelectingText
        if !isSelectingText { view.isSelectable = false }
        view.alwaysBounceVertical = effectivePageAnimation == 3
        view.isScrollEnabled = true
        view.panGestureRecognizer.isEnabled = effectivePageAnimation == 3
        view.showsVerticalScrollIndicator = false
        view.isPagingEnabled = effectivePageAnimation != 3
        view.decelerationRate = effectivePageAnimation == 3 ? .normal : .fast
        context.coordinator.updateInteractionMode(on: view, isScrollMode: effectivePageAnimation == 3)
        view.backgroundColor = backgroundColor
        view.isOpaque = backgroundColor != .clear
        if !isSelectingText {
            view.isSelectable = false
            view.selectedRange = NSRange(location: 0, length: 0)
            view.resignFirstResponder()
        }
        view.textContainerInset = .init(
            top: CGFloat(paddingTop + headerInset),
            left: CGFloat(paddingLeft),
            bottom: CGFloat(paddingBottom + footerInset),
            right: CGFloat(paddingRight)
        )
        let contentKey = text.hashValue
        let primaryContentKey = "\(title)|\(text)".hashValue
        let showsContinuation = effectivePageAnimation == 3 && isContinuationReady && continuationTitle != nil
        let showsPrevious = showsContinuation && isPreviousReady && previousTitle != nil
        let adjacentContentKey = "\(showsPrevious)|\(previousTitle ?? "")|\(previousText)|\(showsContinuation)|\(continuationTitle ?? "")|\(continuationText)".hashValue
        let displaysTitle = titleMode != 2 || isVolume
        let titlePrefix = displaysTitle && !title.isEmpty ? title + "\n" : ""
        let styleKey = "\(contentKey)|\(adjacentContentKey)|\(title)|\(isVolume)|\(fontSize)|\(fontPath)|\(letterSpacing)|\(lineSpacing)|\(paragraphSpacing)|\(paragraphIndent)|\(paddingLeft)|\(paddingRight)|\(paddingTop)|\(paddingBottom)|\(headerInset)|\(footerInset)|\(fontWeight)|\(titleMode)|\(titleSize)|\(titleTopSpacing)|\(titleBottomSpacing)|\(underlineMode)|\(isSelectable)|\(fullJustify)|\(effectivePageAnimation)|\(foregroundColor.hash)|\(titleColor?.readerHex ?? "")|\(titleBold)|\(showsReviewBubbles)|\(reviewBubbleStyle)|\(reviewBubbleAccent)|\(reviewBubbleImageRevision)|\(highlightRevision)|\(paragraphBlankLines)|\(centerText)|\(titleStyleRevision)"
        if context.coordinator.styleKey != styleKey {
            if context.coordinator.shouldDeferRender(in: view) {
                context.coordinator.needsDeferredRender = true
                return
            }
            let primaryContentChanged = context.coordinator.primaryContentKey != primaryContentKey
            if primaryContentChanged,
               let lastTurn = context.coordinator.lastChapterTurnToken,
               lastTurn != chapterTurnToken,
               chapterTurnDirection != 0,
               effectivePageAnimation != 3 {
                context.coordinator.beginChapterTurnTransition(in: view, direction: chapterTurnDirection)
            }
            context.coordinator.lastChapterTurnToken = chapterTurnToken
            let visiblePosition = context.coordinator.contentCharacter(at: view.contentOffset, in: view)
            context.coordinator.resetAutoReadForPageChange()
            context.coordinator.resetPageRangeRetry()
            context.coordinator.contentKey = contentKey
            context.coordinator.primaryContentKey = primaryContentKey
            context.coordinator.styleKey = styleKey
            let typography = ReaderTypography(configuration: self)
            let bodyAttributes = typography.bodyAttributes
            let rendered = NSMutableAttributedString(string: "")
            context.coordinator.previousBodyStart = nil
            context.coordinator.previousBodyEnd = nil
            context.coordinator.continuationSectionStart = nil
            context.coordinator.continuationBodyStart = nil
            if showsPrevious {
                let previousHeading = displaysTitle ? (previousTitle ?? "") + "\n" : ""
                rendered.append(typography.heading(previousTitle ?? "", fallback: previousHeading))
                context.coordinator.previousBodyStart = rendered.length
                rendered.append(NSAttributedString(
                    string: previousText.isEmpty ? String(repeating: "\n", count: 80) : previousText,
                    attributes: bodyAttributes
                ))
                context.coordinator.previousBodyEnd = rendered.length
                rendered.append(NSAttributedString(string: "\n\n", attributes: bodyAttributes))
            }
            context.coordinator.currentSectionStart = rendered.length
            if !titlePrefix.isEmpty {
                rendered.append(typography.heading(title, fallback: titlePrefix))
            }
            context.coordinator.renderedPrefixLength = rendered.length
            rendered.append(NSAttributedString(string: text, attributes: bodyAttributes))
            context.coordinator.currentBodyEnd = rendered.length
            if showsContinuation {
                rendered.append(NSAttributedString(string: "\n\n", attributes: bodyAttributes))
                context.coordinator.continuationSectionStart = rendered.length
                let continuationHeading = displaysTitle ? (continuationTitle ?? "") + "\n" : ""
                rendered.append(typography.heading(continuationTitle ?? "", fallback: continuationHeading))
                context.coordinator.continuationBodyStart = rendered.length
                rendered.append(NSAttributedString(
                    string: continuationText.isEmpty ? String(repeating: "\n", count: 80) : continuationText,
                    attributes: bodyAttributes
                ))
            }
            if let bodyFont = bodyAttributes[.font] as? UIFont {
                ReaderInlineMarkup.decorate(
                    rendered,
                    in: NSRange(location: 0, length: rendered.length),
                    font: bodyFont,
                    foreground: foregroundColor,
                    accent: .systemOrange,
                    showsBubbles: showsReviewBubbles,
                    bubbleStyle: reviewBubbleStyle,
                    bubbleAccent: reviewBubbleAccent,
                    customBubbleRevision: reviewBubbleImageRevision,
                    // EPUB 自带图片：宽不超过正文、高不超过一页（再留一点余量给行距），整张显示不截断。
                    imageBox: {
                        // 视图还没排好版（宽高为 0）时按屏幕算，避免图片被缩成一小条。
                        let bounds = view.bounds.height > 200 ? view.bounds.size : UIScreen.main.bounds.size
                        return CGSize(
                            width: max(bounds.width - CGFloat(paddingLeft + paddingRight) - 8, 40),
                            height: max(bounds.height - CGFloat(paddingTop + headerInset + paddingBottom + footerInset)
                                        - CGFloat(lineSpacing) - CGFloat(paragraphSpacing) - 48, 120)
                        )
                    }()
                )
            }
            // 正则高亮只作用于正文（不含章节标题）。
            var bodyRanges = [NSRange(location: context.coordinator.renderedPrefixLength,
                                      length: context.coordinator.currentBodyEnd - context.coordinator.renderedPrefixLength)]
            if let start = context.coordinator.previousBodyStart, let end = context.coordinator.previousBodyEnd {
                bodyRanges.append(NSRange(location: start, length: end - start))
            }
            if let start = context.coordinator.continuationBodyStart {
                bodyRanges.append(NSRange(location: start, length: rendered.length - start))
            }
            for range in bodyRanges where range.length > 0 && NSMaxRange(range) <= rendered.length {
                ReaderHighlighter.apply(to: rendered, in: range, foreground: foregroundColor)
            }
            context.coordinator.updatePageBreaker(in: view, invalidate: false)
            context.coordinator.isApplyingContent = true
            LegadoCrashLog.mark("排版正文 \(rendered.length) 字符")
            view.attributedText = rendered
            context.coordinator.resetSpeechHighlight()
            context.coordinator.isApplyingContent = false
            LegadoCrashLog.mark("正文已排版")
            context.coordinator.scroll(
                to: primaryContentChanged ? requestedPosition : visiblePosition,
                in: view
            )
            if !rendered.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                context.coordinator.scheduleReveal(in: view)
            }
            let generation = context.coordinator.layoutGeneration
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                guard coordinator?.layoutGeneration == generation else { return }
                coordinator?.reportPage(in: view)
                coordinator?.reportPageRanges(in: view)
            }
        } else if viewportSizeChanged {
            context.coordinator.updatePageBreaker(in: view)
            context.coordinator.scroll(
                to: context.coordinator.pendingRestorePosition ?? readerPosition,
                in: view
            )
            let generation = context.coordinator.layoutGeneration
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                guard coordinator?.layoutGeneration == generation else { return }
                coordinator?.reportPage(in: view)
                coordinator?.reportPageRanges(in: view)
            }
        }
        if let jumpPosition, context.coordinator.lastJumpPosition != jumpPosition {
            context.coordinator.lastJumpPosition = jumpPosition
            context.coordinator.scroll(to: jumpPosition, in: view)
        } else if jumpPosition == nil {
            context.coordinator.lastJumpPosition = nil
        }
        if context.coordinator.lastChapterTurnToken == nil || context.coordinator.styleKey == styleKey {
            context.coordinator.lastChapterTurnToken = chapterTurnToken
        }
        if context.coordinator.lastPageJumpToken != pageJumpToken {
            let isFirst = context.coordinator.lastPageJumpToken == nil
            context.coordinator.lastPageJumpToken = pageJumpToken
            if !isFirst { context.coordinator.turnToPage(pageJumpTarget) }
        }
        context.coordinator.updateSpeechHighlight(
            in: view,
            range: speechHighlight,
            color: speechHighlightColor,
            styleKey: context.coordinator.styleKey
        )
        context.coordinator.updateLoadingFooter(in: view, visible: isLoadingNextChapter)
        context.coordinator.updateAutoRead(
            isRunning: isAutoReading,
            isPaused: isAutoReadPaused,
            secondsPerScreen: secondsPerScreen
        )
        // SwiftUI can reset the bindings after the chapter's TextKit layout has
        // already completed. Reconcile them even when the text/style is unchanged.
        if view.bounds.width > 0, view.bounds.height > 0 {
            context.coordinator.reportPage(in: view)
            if pageRanges.isEmpty { context.coordinator.reportPageRanges(in: view) }
        }
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: ReaderTextView

        // MARK: 打开书时等位置稳定再显示正文
        private var revealStage = 0
        private var revealTicks = 0
        private var revealStable = 0
        private var revealLastOffset = CGPoint.zero
        private var revealLastSize = CGSize.zero

        /// 正文第一次排好后开始观察：位置和大小连续 4 帧不变（定位、对齐分页、状态栏收起都做完了）才显示；最多等约 1.2 秒。
        func scheduleReveal(in view: UITextView) {
            guard revealStage == 0 else { return }
            revealStage = 1
            revealTicks = 0
            revealStable = 0
            revealLastOffset = view.contentOffset
            revealLastSize = view.bounds.size
            revealTick(view)
        }

        private func revealTick(_ view: UITextView) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self, weak view] in
                guard let self, let view, self.revealStage == 1 else { return }
                self.revealTicks += 1
                let offset = view.contentOffset
                let size = view.bounds.size
                if offset == self.revealLastOffset, size == self.revealLastSize, self.pendingRestorePosition == nil {
                    self.revealStable += 1
                } else {
                    self.revealStable = 0
                }
                self.revealLastOffset = offset
                self.revealLastSize = size
                if self.revealStable >= 4 || self.revealTicks >= 75 {
                    self.revealNow(view)
                } else {
                    self.revealTick(view)
                }
            }
        }

        private func revealNow(_ view: UITextView) {
            guard revealStage != 2 else { return }
            revealStage = 2
            UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { view.alpha = 1 }
            // 告诉开书动画「第一页已经停在正确位置」，这时才拿掉动画层。
            Task { @MainActor in ReaderOpenSignal.ready = true }
        }
        var lastChapterTurnToken: Int?
        private weak var chapterTurnSnapshot: UIView?

        private var pendingChapterTurnDirection = 0
        private var chapterTurnGeneration = 0

        /// Freezes the page being left on screen (background included) while
        /// the next chapter's first or last page is laid out underneath. Once
        /// that page is in place, `finishChapterTurnTransition` animates it in
        /// with the same effect as an in-chapter page turn, so crossing a
        /// chapter never shows a blank, half-positioned or loading frame.
        private var chapterTurnSession: PageTurnAnimator.Session?

        func beginChapterTurnTransition(in view: UITextView, direction: Int) {
            let mode = parent.isEInkMode ? 4 : parent.pageAnimation
            // 覆盖、滑动、仿真：跨章也用整页动画（页眉页脚一起动）。
            if mode == 0 || mode == 1 || mode == 2, chapterTurnSession == nil,
               view.bounds.width > 1, view.bounds.height > 1,
               let session = PageTurnAnimator.begin(from: view) {
                chapterTurnSession = session
                pendingChapterTurnDirection = direction
                isTurningPage = true
                chapterTurnGeneration &+= 1
                let generation = chapterTurnGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self, weak view] in
                    guard let self, let view, self.chapterTurnGeneration == generation,
                          self.pendingChapterTurnDirection != 0 else { return }
                    self.finishChapterTurnTransition(in: view)
                }
                return
            }
            guard let window = view.window, let container = view.superview,
                  view.bounds.width > 1, view.bounds.height > 1 else { return }
            let frameInWindow = view.convert(view.bounds, to: window)
            guard let snapshot = window.resizableSnapshotView(
                from: frameInWindow, afterScreenUpdates: false, withCapInsets: .zero
            ) else { return }
            chapterTurnSnapshot?.removeFromSuperview()
            view.layer.removeAllAnimations()
            view.transform = .identity
            snapshot.frame = view.frame
            snapshot.isUserInteractionEnabled = false
            container.insertSubview(snapshot, aboveSubview: view)
            chapterTurnSnapshot = snapshot
            pendingChapterTurnDirection = direction
            isTurningPage = true
            chapterTurnGeneration &+= 1
            let generation = chapterTurnGeneration
            // Safety net: never leave the frozen page up if layout stalls.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self, weak view] in
                guard let self, let view, self.chapterTurnGeneration == generation,
                      self.pendingChapterTurnDirection != 0 else { return }
                self.finishChapterTurnTransition(in: view)
            }
        }

        func finishChapterTurnTransition(in view: UITextView) {
            if let session = chapterTurnSession {
                let direction = pendingChapterTurnDirection
                chapterTurnSession = nil
                pendingChapterTurnDirection = 0
                let mode = parent.isEInkMode ? 4 : parent.pageAnimation
                Task { @MainActor [weak self] in
                    await PageTurnAnimator.finish(session, mode: mode, direction: direction == 0 ? 1 : direction)
                    self?.isTurningPage = false
                    self?.runQueuedTurn()
                }
                return
            }
            let direction = pendingChapterTurnDirection
            guard direction != 0, let snapshot = chapterTurnSnapshot else {
                pendingChapterTurnDirection = 0
                return
            }
            pendingChapterTurnDirection = 0
            let done: () -> Void = { [weak self] in
                view.transform = .identity
                snapshot.removeFromSuperview()
                self?.isTurningPage = false
            }
            let width = view.bounds.width
            switch parent.isEInkMode ? 4 : parent.pageAnimation {
            case 0:
                // Cover: forward reveals the next page from under the old one;
                // backward slides the previous page in over it.
                if direction > 0 {
                    snapshot.layer.shadowColor = UIColor.black.cgColor
                    snapshot.layer.shadowOpacity = 0.18
                    snapshot.layer.shadowRadius = 8
                    snapshot.layer.shadowOffset = CGSize(width: 3, height: 0)
                    UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut]) {
                        snapshot.transform = CGAffineTransform(translationX: -width, y: 0)
                    } completion: { _ in done() }
                } else {
                    view.superview?.insertSubview(snapshot, belowSubview: view)
                    view.transform = CGAffineTransform(translationX: -width, y: 0)
                    UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut]) {
                        view.transform = .identity
                    } completion: { _ in done() }
                }
            case 1:
                // Slide: both pages move together.
                let offset = CGFloat(direction) * width
                view.transform = CGAffineTransform(translationX: offset, y: 0)
                UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut]) {
                    view.transform = .identity
                    snapshot.transform = CGAffineTransform(translationX: -offset, y: 0)
                } completion: { _ in done() }
            case 2:
                guard let container = view.superview else { done(); return }
                UIView.transition(
                    with: container,
                    duration: 0.38,
                    options: direction > 0 ? .transitionCurlUp : .transitionCurlDown,
                    animations: { snapshot.removeFromSuperview() },
                    completion: { _ in done() }
                )
            default:
                done()
            }
        }

        var contentKey = 0
        var primaryContentKey = 0
        var styleKey = ""
        var renderedPrefixLength = 0
        private var speechHighlightKey = ""
        private var speechHighlightApplied: NSRange?
        private var speechHighlightOriginal: [(NSRange, Any?)] = []

        /// 正文整体替换后旧的高亮记录失效，下次按新文本重新上色。
        func resetSpeechHighlight() {
            speechHighlightKey = ""
            speechHighlightApplied = nil
            speechHighlightOriginal = []
        }

        /// 只改正在朗读段落的文字颜色（颜色属性不影响字形度量）：不重新排版，阅读位置和分页都不变。
        func updateSpeechHighlight(in view: UITextView, range: NSRange?, color: UIColor?, styleKey: String) {
            let key: String
            if let range, let color {
                key = "\(range.location)|\(range.length)|\(color.hash)|\(styleKey)|\(renderedPrefixLength)"
            } else {
                key = ""
            }
            guard key != speechHighlightKey else { return }
            speechHighlightKey = key
            let storage = view.textStorage
            let length = storage.length
            if speechHighlightApplied != nil {
                storage.beginEditing()
                for (saved, value) in speechHighlightOriginal {
                    let clipped = NSIntersectionRange(saved, NSRange(location: 0, length: length))
                    guard clipped.length > 0 else { continue }
                    if let value {
                        storage.addAttribute(NSAttributedString.Key.foregroundColor, value: value, range: clipped)
                    } else {
                        storage.removeAttribute(NSAttributedString.Key.foregroundColor, range: clipped)
                    }
                }
                storage.endEditing()
                speechHighlightOriginal = []
                speechHighlightApplied = nil
            }
            guard let range, let color else { return }
            let target = NSIntersectionRange(
                NSRange(location: range.location + renderedPrefixLength, length: range.length),
                NSRange(location: 0, length: length)
            )
            guard target.length > 0 else { return }
            var original: [(NSRange, Any?)] = []
            storage.enumerateAttribute(NSAttributedString.Key.foregroundColor, in: target, options: []) { value, subrange, _ in
                original.append((subrange, value))
            }
            storage.beginEditing()
            storage.addAttribute(NSAttributedString.Key.foregroundColor, value: color, range: target)
            storage.endEditing()
            speechHighlightOriginal = original
            speechHighlightApplied = target
        }
        var currentSectionStart = 0
        var currentBodyEnd = 0
        var previousBodyStart: Int?
        var previousBodyEnd: Int?
        var continuationSectionStart: Int?
        var continuationBodyStart: Int?
        var lastJumpPosition: Int?
        var lastPageJumpToken: Int?
        private(set) var layoutGeneration = 0
        var lastViewportSize = CGSize.zero
        private var isAutoReading = false
        private var isAutoReadPaused = false
        private var secondsPerScreen = 10.0
        private weak var textView: UITextView?
        private var displayLink: CADisplayLink?
        private var lastTimestamp: CFTimeInterval = 0
        private var isUserDragging = false
        private var lastDragOffsetY: CGFloat = 0
        private var dragDirection = 0
        private var didReachEnd = false
        private var didReachStart = false
        private var didEnterPrevious = false
        private var didEnterContinuation = false
        private var pendingPreviousPosition: Int?
        private var pendingContinuationPosition: Int?
        var needsDeferredRender = false
        var isApplyingContent = false
        let pageBreaker = ReaderPageBreaker()
        /// A position that must be shown once the view has a real size. While
        /// it is set, scroll callbacks never overwrite the saved position, so
        /// a layout pass at zero size cannot reset it to the chapter start.
        private(set) var pendingRestorePosition: Int?
        private var pagedBottomPadding: CGFloat = 0
        private var footerInset: CGFloat = 0
        private var isTurningPage = false
        private var isRenderingAutoPage = false
        private var lastReportedPage: Int?
        private var autoPageProgress: CGFloat = 0
        private var eInkElapsed: CFTimeInterval = 0
        private var eInkPageInterval: CFTimeInterval = 10
        private var autoPageTarget: CGFloat?
        private weak var autoPageOverlay: UIImageView?
        private var pageRangeRetryCount = 0
        private weak var nextSwipe: UISwipeGestureRecognizer?
        private weak var upSwipe: UISwipeGestureRecognizer?
        private weak var downSwipe: UISwipeGestureRecognizer?
        private weak var previousSwipe: UISwipeGestureRecognizer?
        private weak var readerTap: UITapGestureRecognizer?
        private weak var loadingFooter: UIView?
        private var didRequestLoadingCancellation = false

        init(parent: ReaderTextView) { self.parent = parent }

        func installDisplayLink(for view: UITextView) {
            textView = view
            let link = CADisplayLink(target: self, selector: #selector(step(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func installGestures(on view: UITextView) {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.delaysTouchesBegan = false
            tap.cancelsTouchesInView = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
            readerTap = tap
            let next = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            next.direction = .left
            view.addGestureRecognizer(next)
            let previous = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            previous.direction = .right
            view.addGestureRecognizer(previous)
            nextSwipe = next
            previousSwipe = previous
            let up = UISwipeGestureRecognizer(target: self, action: #selector(swipedUp(_:)))
            up.direction = .up
            up.isEnabled = false
            view.addGestureRecognizer(up)
            upSwipe = up
            let down = UISwipeGestureRecognizer(target: self, action: #selector(swipedDown(_:)))
            down.direction = .down
            down.isEnabled = false
            view.addGestureRecognizer(down)
            downSwipe = down
            let press = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
            press.minimumPressDuration = 0.45
            view.addGestureRecognizer(press)
        }

        private var lastLongPressTime: CFTimeInterval = 0

        @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, !isSelectingText, let view = textView,
                  parent.onLongPressText != nil, view.textStorage.length > 0 else { return }
            let point = gesture.location(in: view)
            let location = CGPoint(x: point.x - view.textContainerInset.left, y: point.y - view.textContainerInset.top)
            let manager = view.layoutManager
            let glyph = manager.glyphIndex(for: location, in: view.textContainer)
            let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: view.textContainer)
            guard rect.insetBy(dx: -6, dy: -6).contains(location) else { return }
            let character = manager.characterIndexForGlyph(at: glyph)
            guard let range = ReaderTextPick.wordRange(in: view.textStorage.string, at: character) else { return }
            lastLongPressTime = CACurrentMediaTime()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            beginTextSelection(in: view, range: range, at: point)
        }

        /// 长按后进入选字：先选中按住处的词，拖动选择柄可以改选范围，菜单里点「替换」。
        private(set) var isSelectingText = false
        private var isChangingSelection = false
        private var selectionLockedOffset: CGPoint?

        private func beginTextSelection(in view: UITextView, range: NSRange, at point: CGPoint) {
            selectionLockedOffset = isPagedMode ? view.contentOffset : nil
            isSelectingText = true
            isChangingSelection = true
            nextSwipe?.isEnabled = false
            previousSwipe?.isEnabled = false
            if #unavailable(iOS 16.0) {
                UIMenuController.shared.menuItems = [
                    UIMenuItem(title: "替换", action: #selector(ReaderLayoutTextView.readerReplaceSelection(_:)))
                ]
            }
            view.isSelectable = true
            _ = view.becomeFirstResponder()
            view.selectedRange = range
            isChangingSelection = false
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, self.isSelectingText else { return }
                self.presentSelectionMenu(in: view, at: point)
            }
        }

        private func presentSelectionMenu(in view: UITextView, at point: CGPoint) {
            var target = CGRect(origin: point, size: .zero).insetBy(dx: -4, dy: -12)
            if let start = view.selectedTextRange?.start, let end = view.selectedTextRange?.end,
               let textRange = view.textRange(from: start, to: end) {
                let rect = view.firstRect(for: textRange)
                if !rect.isNull, !rect.isInfinite, rect.width > 0 { target = rect }
            }
            if #available(iOS 16.0, *),
               let interaction = view.interactions.compactMap({ $0 as? UIEditMenuInteraction }).first {
                interaction.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: target.midX, y: target.minY)))
            } else {
                UIMenuController.shared.showMenu(from: view, rect: target)
            }
        }

        func endTextSelection(in view: UITextView) {
            guard isSelectingText else { return }
            isSelectingText = false
            isChangingSelection = true
            view.selectedRange = NSRange(location: 0, length: 0)
            view.isSelectable = false
            view.resignFirstResponder()
            if let locked = selectionLockedOffset, view.contentOffset != locked {
                view.setContentOffset(locked, animated: false)
            }
            selectionLockedOffset = nil
            isChangingSelection = false
            let isScrollMode = (parent.isEInkMode ? 4 : parent.pageAnimation) == 3
            nextSwipe?.isEnabled = !isScrollMode
            previousSwipe?.isEnabled = !isScrollMode
        }

        /// 菜单「替换」：把选中的文字交给阅读页弹出替换面板。
        func replaceSelection(in view: UITextView) {
            let range = view.selectedRange
            let text = view.textStorage.string
            guard range.length > 0, NSMaxRange(range) <= (text as NSString).length else { return }
            let selected = ReaderTextPick.stripMarkup((text as NSString).substring(with: range))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let paragraph = ReaderTextPick.make(text: text, at: range.location)?.paragraph ?? selected
            endTextSelection(in: view)
            guard !selected.isEmpty else { return }
            parent.onLongPressText?(ReaderTextPick(word: selected, paragraph: paragraph))
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard isSelectingText, !isChangingSelection, textView.selectedRange.length == 0 else { return }
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView, self.isSelectingText, textView.selectedRange.length == 0 else { return }
                self.endTextSelection(in: textView)
            }
        }

        @available(iOS 16.0, *)
        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard isSelectingText, range.length > 0 else { return nil }
            let replace = UIAction(title: "替换", image: UIImage(systemName: "arrow.left.arrow.right")) { [weak self, weak textView] _ in
                guard let self, let textView else { return }
                self.replaceSelection(in: textView)
            }
            return UIMenu(children: [replace] + suggestedActions)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === readerTap || otherGestureRecognizer === readerTap
        }

        func updateInteractionMode(on view: UITextView, isScrollMode: Bool) {
            // The scroll reader owns the vertical pan gesture. Horizontal
            // swipe recognizers must be disabled there or UIKit can cancel the
            // pan before the user reaches the end of a long chapter.
            nextSwipe?.isEnabled = !isScrollMode && !isSelectingText
            previousSwipe?.isEnabled = !isScrollMode && !isSelectingText
            upSwipe?.isEnabled = !isScrollMode && !isSelectingText && parent.onSwipeUp != nil
            downSwipe?.isEnabled = !isScrollMode && !isSelectingText && parent.onSwipeDown != nil
            view.panGestureRecognizer.isEnabled = isScrollMode
            view.alwaysBounceVertical = isScrollMode
            view.isPagingEnabled = !isScrollMode
            view.showsVerticalScrollIndicator = false
        }

        func updateLoadingFooter(in view: UITextView, visible: Bool) {
            if !visible {
                loadingFooter?.removeFromSuperview()
                loadingFooter = nil
                footerInset = 0
                view.contentInset.bottom = pagedBottomPadding
                didRequestLoadingCancellation = false
                return
            }
            let footer: UIView
            if let loadingFooter {
                footer = loadingFooter
            } else {
                let container = UIView()
                container.isUserInteractionEnabled = false
                let indicator = UIActivityIndicatorView(style: .medium)
                indicator.color = parent.foregroundColor.withAlphaComponent(0.65)
                indicator.startAnimating()
                let label = UILabel()
                label.text = "正在加载下一章…"
                label.textColor = parent.foregroundColor.withAlphaComponent(0.65)
                label.font = .systemFont(ofSize: 13)
                let stack = UIStackView(arrangedSubviews: [indicator, label])
                stack.axis = .horizontal
                stack.spacing = 8
                stack.alignment = .center
                stack.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(stack)
                NSLayoutConstraint.activate([
                    stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                    stack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
                ])
                view.addSubview(container)
                loadingFooter = container
                footer = container
            }
            footerInset = isPagedMode ? 0 : 64
            view.contentInset.bottom = pagedBottomPadding + footerInset
            footer.frame = CGRect(x: 0, y: view.contentSize.height, width: view.bounds.width, height: 52)
        }

        var isPagedMode: Bool {
            (parent.isEInkMode ? 4 : parent.pageAnimation) != 3
        }

        /// The distance between two page tops in paged mode. Only the safe
        /// area is excluded; the bottom content inset is owned by this
        /// coordinator (page padding and the loading footer).
        func pagedStride(for view: UITextView) -> CGFloat {
            let safeBottom = max(view.adjustedContentInset.bottom - view.contentInset.bottom, 0)
            return max(view.bounds.height - view.adjustedContentInset.top - safeBottom, 1)
        }

        func updatePageBreaker(in view: UITextView, invalidate: Bool = true) {
            var stride: CGFloat = 0
            var band: CGFloat = 0
            if isPagedMode, view.bounds.height > 0 {
                stride = pagedStride(for: view)
                band = max(stride - view.textContainerInset.top - view.textContainerInset.bottom, 1)
            }
            guard abs(stride - pageBreaker.stride) > 0.5 || abs(band - pageBreaker.band) > 0.5 else { return }
            pageBreaker.stride = stride
            pageBreaker.band = band
            if stride == 0, pagedBottomPadding != 0 {
                pagedBottomPadding = 0
                view.contentInset.bottom = footerInset
            }
            guard invalidate, view.textStorage.length > 0 else { return }
            view.layoutManager.invalidateLayout(
                forCharacterRange: NSRange(location: 0, length: view.textStorage.length),
                actualCharacterRange: nil
            )
            view.layoutManager.ensureLayout(for: view.textContainer)
        }

        /// Pads the bottom so the last page top is an exact multiple of the
        /// page stride; otherwise the last page would be clamped to the
        /// content end and show a line cut at its top.
        func alignPagedContent(in view: UITextView) {
            guard isPagedMode, pageBreaker.isEnabled, view.textStorage.length > 0 else { return }
            view.layoutManager.ensureLayout(for: view.textContainer)
            let used = view.layoutManager.usedRect(for: view.textContainer)
            let stride = pageBreaker.stride
            let pages = max(Int(floor(max(used.maxY - 0.5, 0) / stride)) + 1, 1)
            let minimum = -view.adjustedContentInset.top
            let safeBottom = max(view.adjustedContentInset.bottom - view.contentInset.bottom, 0)
            let desiredMaximum = minimum + CGFloat(pages - 1) * stride
            let padding = desiredMaximum - view.contentSize.height + view.bounds.height - safeBottom
            guard abs(padding - pagedBottomPadding) > 0.5 else { return }
            pagedBottomPadding = padding
            view.contentInset.bottom = padding + footerInset
        }

        private func pagedIndex(for offset: CGFloat, in view: UITextView) -> Int {
            let stride = pagedStride(for: view)
            let minimum = -view.adjustedContentInset.top
            return max(Int(floor((offset - minimum + 1) / stride)), 0)
        }

        func shouldDeferRender(in view: UITextView) -> Bool {
            parent.pageAnimation == 3 && (isUserDragging || view.isDragging || view.isDecelerating)
        }

        func invalidate() {
            layoutGeneration &+= 1
            resetAutoPage()
            displayLink?.invalidate()
            displayLink = nil
        }

        func updateAutoRead(isRunning: Bool, isPaused: Bool, secondsPerScreen: Double) {
            let wasRunning = isAutoReading
            let wasPaused = isAutoReadPaused
            self.isAutoReading = isRunning
            isAutoReadPaused = isPaused
            self.secondsPerScreen = max(1, secondsPerScreen)
            if wasRunning && !isRunning {
                resetAutoPage()
            } else if !wasRunning && isRunning {
                didReachEnd = false
                lastTimestamp = 0
                eInkPageInterval = self.secondsPerScreen
            } else if isPaused || wasPaused != isPaused {
                lastTimestamp = 0
            }
        }

        func resetAutoReadForPageChange() {
            didReachEnd = false
            didReachStart = false
            lastReportedPage = nil
            didEnterPrevious = false
            didEnterContinuation = false
            pendingPreviousPosition = nil
            pendingContinuationPosition = nil
            resetAutoPage()
        }

        func scroll(to characterPosition: Int, in view: UITextView) {
            guard !view.text.isEmpty else { return }
            pendingRestorePosition = characterPosition
            guard view.bounds.width > 0, view.bounds.height > 0 else { return }
            layoutGeneration &+= 1
            let generation = layoutGeneration
            let prefix = characterPosition == 0 && parent.pageAnimation == 3
                ? currentSectionStart
                : renderedPrefixLength
            let location = ReaderPositionResolver.renderedLocation(
                position: characterPosition,
                prefixLength: prefix,
                renderedLength: view.text.utf16.count
            )
            // 先同步定位一次，避免新内容第一帧停在章节开头、下一帧再跳到阅读位置（打开书时的残影）。
            if isPagedMode, pageBreaker.isEnabled, pageBreaker.stride > 0 {
                alignPagedContent(in: view)
                let glyph = view.layoutManager.glyphIndexForCharacter(at: location)
                let y = view.layoutManager.boundingRect(
                    forGlyphRange: NSRange(location: glyph, length: 1),
                    in: view.textContainer
                ).origin.y
                let limits = scrollLimits(for: view)
                let page = floor(max(y + 1, 0) / pageBreaker.stride)
                let target = min(max(limits.minimum + page * pageBreaker.stride, limits.minimum), limits.maximum)
                if abs(view.contentOffset.y - target) > 0.5 {
                    view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                view.layoutManager.ensureLayout(for: view.textContainer)
                let glyph = view.layoutManager.glyphIndexForCharacter(at: location)
                var point = view.layoutManager.boundingRect(
                    forGlyphRange: NSRange(location: glyph, length: 1),
                    in: view.textContainer
                ).origin
                let limits = self.scrollLimits(for: view)
                if self.isPagedMode, self.pageBreaker.isEnabled {
                    self.alignPagedContent(in: view)
                    let pagedLimits = self.scrollLimits(for: view)
                    let page = floor(max(point.y + 1, 0) / self.pageBreaker.stride)
                    let target = min(
                        max(pagedLimits.minimum + page * self.pageBreaker.stride, pagedLimits.minimum),
                        pagedLimits.maximum
                    )
                    view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                    self.pendingRestorePosition = nil
                    self.reportRestoredPosition(in: view)
                    self.finishChapterTurnTransition(in: view)
                    return
                }
                point.y += view.textContainerInset.top
                let target = min(
                    max(point.y - view.adjustedContentInset.top, limits.minimum),
                    limits.maximum
                )
                view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                self.pendingRestorePosition = nil
                self.reportRestoredPosition(in: view)
                self.finishChapterTurnTransition(in: view)
            }
        }

        /// Restores a position deferred while the view had no size.
        func restorePendingPositionIfNeeded(in view: UITextView) {
            guard let pendingRestorePosition, view.bounds.width > 0, view.bounds.height > 0 else { return }
            scroll(to: pendingRestorePosition, in: view)
        }

        private func reportRestoredPosition(in view: UITextView) {
            reportPage(in: view)
            let character = contentCharacter(at: view.contentOffset, in: view)
            guard character != parent.readerPosition, !isPagedMode || pageBreaker.isEnabled else { return }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                self.parent.readerPosition = character
            }
        }

        private func readingViewportHeight(for view: UITextView) -> CGFloat {
            if isPagedMode, pageBreaker.isEnabled { return pagedStride(for: view) }
            return max(
                view.bounds.height
                    - view.adjustedContentInset.top
                    - view.adjustedContentInset.bottom
                    - view.textContainerInset.top
                    - view.textContainerInset.bottom,
                1
            )
        }

        private func scrollLimits(for view: UITextView) -> (minimum: CGFloat, maximum: CGFloat) {
            let minimum = -view.adjustedContentInset.top
            let maximum = max(
                view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom,
                minimum
            )
            return (minimum, maximum)
        }

        private func pageMetrics(for view: UITextView) -> (current: Int, total: Int) {
            let pageHeight = readingViewportHeight(for: view)
            if parent.pageAnimation == 3, currentBodyEnd > currentSectionStart {
                view.layoutManager.ensureLayout(for: view.textContainer)
                let glyphCount = view.layoutManager.numberOfGlyphs
                if glyphCount > 0 {
                    let first = min(view.layoutManager.glyphIndexForCharacter(at: currentSectionStart), glyphCount - 1)
                    let last = min(view.layoutManager.glyphIndexForCharacter(at: currentBodyEnd - 1), glyphCount - 1)
                    let start = view.layoutManager.boundingRect(
                        forGlyphRange: NSRange(location: first, length: 1), in: view.textContainer
                    ).minY + view.textContainerInset.top - view.adjustedContentInset.top
                    let end = view.layoutManager.boundingRect(
                        forGlyphRange: NSRange(location: last, length: 1), in: view.textContainer
                    ).maxY + view.textContainerInset.top - view.adjustedContentInset.top
                    let total = max(Int(ceil((end - start) / pageHeight)), 1)
                    let position = max(view.contentOffset.y - start, 0)
                    return (min(Int(floor(position / pageHeight)) + 1, total), total)
                }
            }
            let limits = scrollLimits(for: view)
            let scrollRange = max(limits.maximum - limits.minimum, 0)
            let total = max(Int(ceil(scrollRange / pageHeight)) + 1, 1)
            guard total > 1 else { return (1, 1) }
            let position = min(max(view.contentOffset.y - limits.minimum, 0), scrollRange)
            let current = position >= scrollRange - 0.5
                ? total
                : min(Int(floor((position + 1) / pageHeight)) + 1, total)
            return (current, total)
        }

        private func renderedCharacter(at offset: CGPoint, in view: UITextView) -> Int {
            guard !view.text.isEmpty else { return 0 }
            let point = CGPoint(
                x: view.textContainerInset.left + 1,
                y: isPagedMode && pageBreaker.isEnabled
                    ? CGFloat(pagedIndex(for: offset.y, in: view)) * pageBreaker.stride + 1
                    : offset.y + view.textContainerInset.top + 1
            )
            let glyphCount = view.layoutManager.numberOfGlyphs
            guard glyphCount > 0 else { return 0 }
            let glyph = min(view.layoutManager.glyphIndex(for: point, in: view.textContainer), glyphCount - 1)
            let character = view.layoutManager.characterIndexForGlyph(at: glyph)
            return min(max(character, 0), view.text.utf16.count)
        }

        func contentCharacter(at offset: CGPoint, in view: UITextView) -> Int {
            let character = renderedCharacter(at: offset, in: view)
            return min(max(character - renderedPrefixLength, 0), parent.text.utf16.count)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            // 选字时固定当前页：拖动选择柄不能把正文拖上拖下（否则页面会错位截断）。
            if isSelectingText, let locked = selectionLockedOffset, scrollView.contentOffset != locked {
                scrollView.contentOffset = locked
                return
            }
            guard !isRenderingAutoPage, !isApplyingContent else { return }
            guard let view = scrollView as? UITextView, !view.text.isEmpty else { return }
            if parent.isLoadingNextChapter, !didRequestLoadingCancellation {
                let textBottom = max(
                    view.contentSize.height - view.bounds.height
                        + view.adjustedContentInset.bottom - view.contentInset.bottom,
                    -view.adjustedContentInset.top
                )
                if view.contentOffset.y < textBottom - 44 {
                    didRequestLoadingCancellation = true
                    DispatchQueue.main.async { [weak self] in self?.parent.onCancelNextLoading() }
                }
            }
            if isUserDragging {
                let delta = scrollView.contentOffset.y - lastDragOffsetY
                if abs(delta) > 0.5 { dragDirection = delta > 0 ? 1 : -1 }
                lastDragOffsetY = scrollView.contentOffset.y
            }
            let metrics = pageMetrics(for: view)
            reportPage(in: view)
            if let lastReportedPage, lastReportedPage != metrics.current {
                self.lastReportedPage = metrics.current
                let generation = layoutGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onPageChanged()
                }
            } else if lastReportedPage == nil {
                lastReportedPage = metrics.current
            }
            let contentCharacter = contentCharacter(at: scrollView.contentOffset, in: view)
            let renderedCharacter = renderedCharacter(at: scrollView.contentOffset, in: view)
            if let previousBodyStart,
               let previousBodyEnd,
               renderedCharacter < currentSectionStart {
                pendingContinuationPosition = nil
                let position = min(max(renderedCharacter - previousBodyStart, 0), max(previousBodyEnd - previousBodyStart - 1, 0))
                if isUserDragging || view.isDecelerating {
                    pendingPreviousPosition = position
                    return
                }
                guard !didEnterPrevious else { return }
                didEnterPrevious = true
                let generation = layoutGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredPrevious(position)
                }
                return
            }
            if let continuationSectionStart,
               let continuationBodyStart,
               renderedCharacter >= continuationSectionStart {
                pendingPreviousPosition = nil
                let position = max(renderedCharacter - continuationBodyStart, 0)
                if isUserDragging || view.isDecelerating {
                    pendingContinuationPosition = position
                    return
                }
                guard !didEnterContinuation else { return }
                didEnterContinuation = true
                let generation = layoutGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredContinuation(position)
                }
                return
            }
            pendingPreviousPosition = nil
            pendingContinuationPosition = nil
            guard pendingRestorePosition == nil, contentCharacter != parent.readerPosition else { return }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                self.parent.readerPosition = contentCharacter
            }
        }

        func reportPage(in view: UITextView) {
            guard view.bounds.width > 0, view.bounds.height > 0 else { return }
            alignPagedContent(in: view)
            let metrics = pageMetrics(for: view)
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-uiPagingDiagnostics") {
                view.accessibilityLabel = "bounds=\(view.bounds.size) content=\(view.contentSize) used=\(view.layoutManager.usedRect(for: view.textContainer)) mode=\(parent.pageAnimation) pages=\(metrics.total)"
            }
            #endif
            guard metrics.current != parent.currentPage || metrics.total != parent.totalPages else { return }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                self.parent.currentPage = metrics.current
                self.parent.totalPages = metrics.total
            }
        }

        func reportPageRanges(in view: UITextView) {
            guard view.bounds.width > 0, view.bounds.height > 0 else { return }
            if parent.pageAnimation == 3 {
                let ranges = parent.text.isEmpty
                    ? []
                    : [NSRange(location: 0, length: parent.text.utf16.count)]
                guard ranges != parent.pageRanges else { return }
                DispatchQueue.main.async { [weak self] in self?.parent.pageRanges = ranges }
                return
            }
            guard !view.text.isEmpty else { return }
            view.layoutManager.ensureLayout(for: view.textContainer)
            let pageHeight = readingViewportHeight(for: view)
            let limits = scrollLimits(for: view)
            let metrics = pageMetrics(for: view)
            var ranges: [NSRange] = []
            for page in 0..<metrics.total {
                let offset = page == metrics.total - 1
                    ? limits.maximum
                    : min(limits.minimum + CGFloat(page) * pageHeight, limits.maximum)
                let rect = pageBreaker.isEnabled
                    ? CGRect(
                        x: 0,
                        y: CGFloat(page) * pageBreaker.stride,
                        width: max(view.textContainer.size.width, 1),
                        height: pageBreaker.band
                    )
                    : CGRect(
                        x: 0,
                        y: max(0, offset + view.textContainerInset.top),
                        width: max(view.textContainer.size.width, 1),
                        height: pageHeight
                    )
                let glyphRange = view.layoutManager.glyphRange(
                    forBoundingRect: rect,
                    in: view.textContainer
                )
                guard glyphRange.length > 0 else { continue }
                let characterRange = view.layoutManager.characterRange(
                    forGlyphRange: glyphRange,
                    actualGlyphRange: nil
                )
                let start = max(characterRange.location - renderedPrefixLength, 0)
                let end = min(
                    characterRange.location + characterRange.length - renderedPrefixLength,
                    parent.text.utf16.count
                )
                guard end > start else { continue }
                let range = NSRange(location: start, length: end - start)
                if ranges.last?.location == range.location,
                   ranges.last?.length == range.length { continue }
                ranges.append(range)
            }
            if ranges.isEmpty {
                guard pageRangeRetryCount < 10 else { return }
                pageRangeRetryCount += 1
                let generation = layoutGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.reportPageRanges(in: view)
                }
                return
            }
            pageRangeRetryCount = 0
            guard ranges != parent.pageRanges else { return }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                self.parent.pageRanges = ranges
            }
        }

        func resetPageRangeRetry() {
            pageRangeRetryCount = 0
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isUserDragging = true
            lastDragOffsetY = scrollView.contentOffset.y
            dragDirection = 0
            didReachEnd = false
            didReachStart = false
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if parent.pageAnimation == 3, let view = scrollView as? UITextView {
                triggerChapterBoundaryIfNeeded(in: view)
            }
            if !decelerate {
                isUserDragging = false
                flushPendingChapterTransition()
                requestDeferredRenderIfNeeded()
            }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            if parent.pageAnimation == 3, let view = scrollView as? UITextView {
                triggerChapterBoundaryIfNeeded(in: view)
            }
            isUserDragging = false
            flushPendingChapterTransition()
            requestDeferredRenderIfNeeded()
        }

        private func requestDeferredRenderIfNeeded() {
            guard needsDeferredRender else { return }
            needsDeferredRender = false
            DispatchQueue.main.async { [weak self] in self?.parent.onDeferredRender() }
        }

        private func flushPendingChapterTransition() {
            let previous = pendingPreviousPosition
            let continuation = pendingContinuationPosition
            pendingPreviousPosition = nil
            pendingContinuationPosition = nil
            let generation = layoutGeneration
            if let previous, !didEnterPrevious {
                didEnterPrevious = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredPrevious(previous)
                }
            } else if let continuation, !didEnterContinuation {
                didEnterContinuation = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredContinuation(continuation)
                }
            }
        }

        private func triggerChapterBoundaryIfNeeded(in view: UITextView) {
            let (minimum, maximum) = scrollLimits(for: view)
            let atEnd = view.contentOffset.y >= maximum - 0.5
            let atStart = view.contentOffset.y <= minimum + 0.5
            if atEnd, dragDirection > 0, continuationSectionStart == nil, !didReachEnd {
                didReachEnd = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
            } else if atStart, dragDirection < 0, previousBodyStart == nil, !didReachStart {
                didReachStart = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.onReachedStart(contentCharacter(at: view.contentOffset, in: view))
            }
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = textView, gesture.state == .ended else { return }
            // 选字状态下点一下只取消选择，不翻页、不呼出菜单。
            if isSelectingText {
                // 点在选中的文字上：重新弹出菜单；点在别处：取消选择。
                let point = gesture.location(in: view)
                let location = CGPoint(x: point.x - view.textContainerInset.left, y: point.y - view.textContainerInset.top)
                let glyph = view.layoutManager.glyphIndex(for: location, in: view.textContainer)
                let character = view.layoutManager.characterIndexForGlyph(at: glyph)
                if view.selectedRange.length > 0, NSLocationInRange(character, view.selectedRange) {
                    presentSelectionMenu(in: view, at: point)
                } else {
                    endTextSelection(in: view)
                }
                return
            }
            if CACurrentMediaTime() - lastLongPressTime < 0.6 { return }
            let point = gesture.location(in: view)
            // UIScrollView changes its bounds origin as content scrolls, and
            // gesture locations use that content coordinate space. Convert
            // back to viewport coordinates before dividing the visible screen
            // into the 3×3 tap grid.
            if let link = link(at: point, in: view) {
                parent.onOpenLink?(link)
                return
            }
            let viewportX = point.x - view.bounds.minX
            let viewportY = point.y - view.bounds.minY
            let column = min(max(Int(viewportX / max(view.bounds.width / 3, 1)), 0), 2)
            let row = min(max(Int(viewportY / max(view.bounds.height / 3, 1)), 0), 2)
            let index = row * 3 + column
            let action = index == 4
                ? 0
                : (parent.clickActions.indices.contains(index) ? parent.clickActions[index] : 0)

            if parent.pageAnimation == 3, action == 1 || action == 2 {
                return
            }
            switch action {
            case 1: turnPage(1)
            case 2: turnPage(-1)
            case -1: break
            default: parent.onTapAction(action)
            }
        }

        private func link(at point: CGPoint, in view: UITextView) -> URL? {
            guard parent.onOpenLink != nil, view.textStorage.length > 0 else { return nil }
            let location = CGPoint(x: point.x - view.textContainerInset.left, y: point.y - view.textContainerInset.top)
            let manager = view.layoutManager
            let glyph = manager.glyphIndex(for: location, in: view.textContainer)
            let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: view.textContainer)
            guard rect.insetBy(dx: -8, dy: -8).contains(location) else { return nil }
            let character = manager.characterIndexForGlyph(at: glyph)
            guard character < view.textStorage.length else { return nil }
            return view.textStorage.attribute(.readerLink, at: character, effectiveRange: nil) as? URL
        }

        /// 「上滑退出阅读」：只在按页翻的模式里生效（滚动模式上滑是滚动）。
        @objc private func swipedUp(_ gesture: UISwipeGestureRecognizer) {
            guard !isSelectingText, let exit = parent.onSwipeUp else { return }
            let effective = parent.isEInkMode ? 4 : parent.pageAnimation
            guard effective != 3 else { return }
            exit()
        }

        /// 「下拉加入书签」：同样只在按页翻的模式里生效。
        @objc private func swipedDown(_ gesture: UISwipeGestureRecognizer) {
            guard !isSelectingText, let add = parent.onSwipeDown else { return }
            let effective = parent.isEInkMode ? 4 : parent.pageAnimation
            guard effective != 3 else { return }
            add()
        }

        @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
            turnPage(gesture.direction == .left ? 1 : -1)
        }

        private func turnPage(_ direction: Int) {
            if isTurningPage {
                queuedTurn = max(min(queuedTurn + direction, 2), -2)
                return
            }
            guard let view = textView else { return }
            if isAutoReading { resetAutoReadForPageChange() }
            let pageHeight = readingViewportHeight(for: view)
            let (minimum, maximum) = scrollLimits(for: view)
            let base = pageBreaker.isEnabled
                ? minimum + CGFloat(pagedIndex(for: view.contentOffset.y, in: view)) * pageHeight
                : view.contentOffset.y
            let target = min(max(base + CGFloat(direction) * pageHeight, minimum), maximum)
            if direction < 0, view.contentOffset.y <= minimum + 0.5 {
                parent.onReachedStart(contentCharacter(at: view.contentOffset, in: view))
                return
            }
            if direction > 0, view.contentOffset.y >= maximum - 0.5 {
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
                return
            }
            animateTurn(to: target, direction: direction, in: view)
        }

        /// 页眉页脚编辑里点「首页 / 正文」：带当前翻页动画翻到本章第 `page` 页（0 起）。
        func turnToPage(_ page: Int) {
            guard !isTurningPage, let view = textView, isPagedMode, parent.pageAnimation != 3 else { return }
            let pageHeight = readingViewportHeight(for: view)
            let (minimum, maximum) = scrollLimits(for: view)
            let current = pageBreaker.isEnabled ? pagedIndex(for: view.contentOffset.y, in: view) : Int((view.contentOffset.y - minimum) / max(pageHeight, 1))
            guard page != current else { return }
            let target = min(max(minimum + CGFloat(page) * pageHeight, minimum), maximum)
            guard abs(target - view.contentOffset.y) > 0.5 else { return }
            if isAutoReading { resetAutoReadForPageChange() }
            animateTurn(to: target, direction: page > current ? 1 : -1, in: view)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { [weak self, weak view] in
                guard let self, let view else { return }
                self.reportPage(in: view)
                self.parent.onPageChanged()
            }
        }

        private func animateTurn(to target: CGFloat, direction: Int, in view: UITextView) {
            let mode = parent.isEInkMode ? 4 : parent.pageAnimation
            guard mode == 0 || mode == 1 || mode == 2 else {
                if mode == 4 {
                    view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                    return
                }
                isTurningPage = true
                view.setContentOffset(CGPoint(x: 0, y: target), animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in self?.isTurningPage = false }
                return
            }
            // 整页动画：先拍下整页（含页眉页脚）盖住，正文跳到新页，等页眉页脚也更新好，再拍新页一起动。
            guard let session = PageTurnAnimator.begin(from: view) else {
                view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                return
            }
            isTurningPage = true
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            view.layoutIfNeeded()
            Task { @MainActor [weak self] in
                await PageTurnAnimator.finish(session, mode: mode, direction: direction)
                self?.isTurningPage = false
                self?.runQueuedTurn()
            }
        }

        /// 动画进行中又点了翻页：记下来，动画结束接着翻，不丢点击。
        private var queuedTurn = 0

        private func runQueuedTurn() {
            guard queuedTurn != 0 else { return }
            let direction = queuedTurn > 0 ? 1 : -1
            queuedTurn -= direction
            turnPage(direction)
        }

        private func resetAutoPage() {
            autoPageProgress = 0
            eInkElapsed = 0
            eInkPageInterval = secondsPerScreen
            autoPageTarget = nil
            autoPageOverlay?.removeFromSuperview()
            autoPageOverlay = nil
            lastTimestamp = 0
        }

        private func prepareAutoPage(in view: UITextView) -> Bool {
            let pageHeight = readingViewportHeight(for: view)
            let maximum = scrollLimits(for: view).maximum
            guard view.contentOffset.y < maximum - 0.5 else { return false }
            let target = min(view.contentOffset.y + pageHeight, maximum)
            let originalOffset = view.contentOffset
            isRenderingAutoPage = true
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            view.layoutIfNeeded()
            let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
            let image = renderer.image { context in view.layer.render(in: context.cgContext) }
            view.setContentOffset(originalOffset, animated: false)
            isRenderingAutoPage = false

            let overlay = UIImageView(image: image)
            overlay.isUserInteractionEnabled = false
            overlay.contentMode = .top
            overlay.clipsToBounds = true
            overlay.layer.borderColor = view.tintColor.cgColor
            overlay.layer.borderWidth = 0
            overlay.frame = CGRect(x: 0, y: originalOffset.y, width: view.bounds.width, height: 0)
            view.addSubview(overlay)
            autoPageOverlay = overlay
            autoPageTarget = target
            return true
        }

        private func advancePagedAutoRead(in view: UITextView, elapsed: CFTimeInterval) {
            if autoPageOverlay == nil, !prepareAutoPage(in: view) {
                guard !didReachEnd else { return }
                didReachEnd = true
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
                return
            }
            didReachEnd = false
            let pageHeight = readingViewportHeight(for: view)
            autoPageProgress += pageHeight / CGFloat(secondsPerScreen) * CGFloat(elapsed)
            let revealedHeight = min(autoPageProgress, pageHeight)
            if let overlay = autoPageOverlay {
                overlay.frame = CGRect(
                    x: 0,
                    y: view.contentOffset.y,
                    width: view.bounds.width,
                    height: revealedHeight
                )
                overlay.layer.borderWidth = revealedHeight > 0 ? 0.5 : 0
            }
            guard autoPageProgress >= pageHeight, let target = autoPageTarget else { return }
            autoPageOverlay?.removeFromSuperview()
            autoPageOverlay = nil
            autoPageTarget = nil
            autoPageProgress = 0
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }

        private func advanceEInkAutoRead(in view: UITextView, elapsed: CFTimeInterval) {
            eInkElapsed += elapsed
            guard eInkElapsed >= eInkPageInterval else { return }
            eInkElapsed = 0
            eInkPageInterval = secondsPerScreen
            let pageHeight = readingViewportHeight(for: view)
            let maximum = scrollLimits(for: view).maximum
            guard view.contentOffset.y < maximum - 0.5 else {
                guard !didReachEnd else { return }
                didReachEnd = true
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
                return
            }
            didReachEnd = false
            let target = min(view.contentOffset.y + pageHeight, maximum)
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }

        @objc private func step(_ link: CADisplayLink) {
            guard isAutoReading, !isAutoReadPaused, !isUserDragging, let view = textView else {
                lastTimestamp = link.timestamp
                return
            }
            guard lastTimestamp > 0 else {
                lastTimestamp = link.timestamp
                return
            }
            let elapsed = link.timestamp - lastTimestamp
            lastTimestamp = link.timestamp
            if parent.isEInkMode {
                advanceEInkAutoRead(in: view, elapsed: elapsed)
                return
            }
            if parent.pageAnimation != 3 {
                advancePagedAutoRead(in: view, elapsed: elapsed)
                return
            }
            let maximum = scrollLimits(for: view).maximum
            let next = view.contentOffset.y
                + readingViewportHeight(for: view) / CGFloat(secondsPerScreen) * CGFloat(elapsed)
            if next >= maximum - 0.5 {
                view.setContentOffset(CGPoint(x: 0, y: maximum), animated: false)
                guard !didReachEnd else { return }
                didReachEnd = true
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
            } else {
                didReachEnd = false
                view.setContentOffset(CGPoint(x: 0, y: next), animated: false)
            }
        }
    }
}


/// 长按选中的文字：按住处的词语，以及所在整段（已去掉段评/插图标记）。
struct ReaderTextPick: Identifiable, Equatable {
    let id = UUID()
    var word: String
    var paragraph: String

    static func make(text: String, at index: Int) -> ReaderTextPick? {
        let ns = text as NSString
        guard index >= 0, index < ns.length else { return nil }
        let paragraphRange = ns.paragraphRange(for: NSRange(location: index, length: 0))
        let raw = ns.substring(with: paragraphRange)
        let paragraph = stripMarkup(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !paragraph.isEmpty else { return nil }
        let unit = ns.substring(with: NSRange(location: index, length: 1))
        guard !unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // 如果按在段评/插图标记上，只返回段落。
        if let expression = ReaderInlineMarkup.tagExpression,
           expression.matches(in: text, range: paragraphRange).contains(where: { NSLocationInRange(index, $0.range) }) {
            return ReaderTextPick(word: "", paragraph: paragraph)
        }
        let word = wordRange(in: text, at: index).map { ns.substring(with: $0) } ?? unit
        return ReaderTextPick(word: word.trimmingCharacters(in: .whitespacesAndNewlines), paragraph: paragraph)
    }

    /// 按住处的词语范围；不在正文字符上（空白、段评/插图标记）时返回 nil。
    static func wordRange(in text: String, at index: Int) -> NSRange? {
        let ns = text as NSString
        guard index >= 0, index < ns.length else { return nil }
        let unit = ns.substring(with: NSRange(location: index, length: 1))
        guard !unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let paragraphRange = ns.paragraphRange(for: NSRange(location: index, length: 0))
        if let expression = ReaderInlineMarkup.tagExpression,
           expression.matches(in: text, range: paragraphRange).contains(where: { NSLocationInRange(index, $0.range) }) {
            return nil
        }
        let tokenizer = CFStringTokenizerCreate(nil, ns as CFString, CFRange(location: paragraphRange.location, length: paragraphRange.length),
                                                kCFStringTokenizerUnitWord, Locale(identifier: "zh_Hans") as CFLocale)
        if CFStringTokenizerGoToTokenAtIndex(tokenizer, index) != [] {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            if range.location != kCFNotFound, range.length > 0, range.length <= 40,
               NSLocationInRange(index, NSRange(location: range.location, length: range.length)) {
                return NSRange(location: range.location, length: range.length)
            }
        }
        return NSRange(location: index, length: 1)
    }

    static func stripMarkup(_ value: String) -> String {
        guard let expression = ReaderInlineMarkup.tagExpression, ReaderInlineMarkup.containsMarkup(value) else { return value }
        return expression.stringByReplacingMatches(in: value, range: NSRange(location: 0, length: (value as NSString).length), withTemplate: "")
    }

    static func == (lhs: ReaderTextPick, rhs: ReaderTextPick) -> Bool { lhs.id == rhs.id }
}

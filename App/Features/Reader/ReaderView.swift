@preconcurrency import AVFoundation
import AVKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ReaderView: View {
    private var usesEPUBLayout = true

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.appTheme) private var appTheme
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @StateObject private var model: ReaderViewModel
    private var book: Book { model.book }
    @State private var sourceSwitchBook: Book?
    /// 朗读是应用级的：关掉阅读页、锁屏后继续读（ReadAloudSession 接着取下一章、保存进度）。
    @ObservedObject private var speech = ReaderSpeechController.shared
    @ObservedObject private var readAloud = ReadAloudSession.shared
    @State private var showsTableOfContents = false
    @State private var showsBookmarks = false
    /// 书签列表的分栏：0 书签、1 重点（原书排版 EPUB 的高亮 / 底线 / 笔记）。
    @State private var bookmarkTab = 0
    @ObservedObject private var annotationStore = EPUBAnnotationStore.shared
    @State private var illustrationChapter: BookChapter?
    /// 正文里轻点的 EPUB 图片：全屏查看。
    @State private var previewImage: ReaderPreviewImage?
    /// 本地 EPUB 用自研 CoreText 引擎显示：是否保留书里的样式（对齐、缩进、颜色、边距），是否竖排。
    @AppStorage("epubVerticalText") private var epubVerticalText = false
    /// EPUB 从右往左翻页（全局开关；书里声明了方向的书按这本书自己的记录，见 EPUBBookDirection）。
    @AppStorage("epubRightToLeft") private var epubRightToLeft = false
    /// 这本书自己的排版方向（书里声明了竖排 / 从右往左时第一次打开记下；用户在这本书里改过就按用户的）。
    @State private var epubBookDirection: EPUBBookDirection.Record?
    @AppStorage("epubPublisherStyles") private var epubPublisherStyles = true
    /// 「章节标题样式」也用在 EPUB 的标题上（默认按原书）。
    @AppStorage("epubTitleStyle") private var epubTitleStyle = false
    /// EPUB「编辑正文」的版本（保存 / 恢复原文后加一，引擎按新的改动重新排版）。
    @AppStorage(EPUBEditStore.revisionKey) private var epubEditRevision = 0
    /// 正在编辑正文的 EPUB 文件（spine 路径）。
    @State private var epubEditPath: String?
    /// 原书排版正文区的当前位置（不触发界面刷新，翻页时阅读页不用整页重算）。
    @State private var epubBridge = EPUBPaneBridge()
    /// 原书排版的朗读：正在读的 spine 和各段在引擎文字里的范围（引用类型，跟读时不触发整页刷新）。
    private var epubSpeech: EPUBSpeechSession { ReadAloudSession.shared.epub }
    @State private var showsAutoReadControls = false
    @State private var showsStyleControls = false
    @State private var isAutoReading = false
    @State private var showsReaderMenu = false
    @State private var followsSystemBrightness = true
    @State private var readerBrightness = Double(UIScreen.main.brightness)
    @State private var brightnessBeforeReading = Double(UIScreen.main.brightness)
    @State private var tocDescending = false
    @State private var showsContentSearch = false
    @State private var showsReplaceRules = false
    /// 打开替换规则管理时的规则（关掉时有变化才重新净化本章）。
    @State private var replaceRulesSnapshot: [ReplaceRule] = []
    @State private var quickReplacePick: ReaderTextPick?
    @State private var showsReaderSettings = false
    @State private var showsBookActions = false
    /// 底栏「大小」快捷面板（替换底栏显示）。
    @State private var showsQuickStyle = false
    /// 「大小」面板里打开的设置页（朗读设置、高亮、气泡、标题样式、页眉页脚）。
    @State private var quickStyleDestination: ReaderQuickStyleAction?
    /// 阅读页顶部的轻提示（刷新目录、清缓存等结果）。
    @State private var readerNotice: String?
    @State private var readerNoticeTask: Task<Void, Never>?
    @State private var isRefreshingToc = false
    /// 自动换源横幅：「正在自动换源…」一直显示到有结果，结果再停留几秒。
    @State private var autoSourceNotice: String?
    @State private var autoSourceNoticeTask: Task<Void, Never>?
    @State private var isAutoChangingSource = false
    /// 打开书时检查过书源是否还在（每次打开只查一次）。
    @State private var checkedSourceOnOpen = false
    @AppStorage(SourceSwitchOptions.autoChangeKey) private var autoChangeSourceEnabled = true
    /// 阅读页里打开了书源登录：关掉登录页后自动重试本章。
    @State private var retriesAfterLogin = false
    /// 打开登录页前的登录信息指纹（登录界面型书源）：关掉时变了就说明登录过，本章重新获取。
    @State private var loginStampBeforeLogin: String?
    /// 阅读页内「缓存」面板。
    @State private var showsCacheSheet = false
    /// 退出阅读时，书还不在书架上：先问是否加入书架。
    @State private var showsAddToShelfPrompt = false
    /// 拖动底部进度条时的本章位置（0…1）；松手后跳转，拖动过程中只预览页码。
    @State private var scrubFraction: Double?
    @State private var showsClickActionSettings = false
    @State private var showsContentEditor = false
    @State private var editedContent = ""
    @State private var contentEditError: String?
    @State private var backgroundImage: UIImage?
    @State private var readerJumpPosition: Int?
    /// 页眉页脚编辑「首页 / 正文」：带翻页动画翻到本章第 N 页。
    @State private var tipPageJumpToken = 0
    @State private var tipPageJumpTarget = 0
    @State private var contentSearchQuery = ""
    /// 原书排版的全书搜索结果（引擎文字里的精确位置）。
    @State private var epubSearchHits: [EPUBNativeReaderController.SearchHit] = []
    @State private var epubSearching = false
    /// 本地 TXT 的全书搜索（Yuedu 的全书搜索；以前只能搜本章）。
    @State private var txtSearchWholeBook = true
    @State private var txtSearchHits: [LocalTextSearchHit] = []
    @State private var txtSearching = false
    /// 点了另一章的搜索结果：那一章载入后跳到这一处。
    @State private var pendingSearchJump: LocalTextSearchHit?
    @State private var pendingSearchQuery = ""
    @State private var readerPosition = 0
    @State private var readerPageRanges: [NSRange] = []
    @State private var speechPageIndex = 0
    /// 朗读时用户自己翻到别的页（参考 Yuedu-reader）：暂停跟读，不把页面拉回朗读那一页；显示「回到朗读位置」。
    @State private var speechFollowSuspended = false
    /// 跟读自己发起的跳转目标（文字排版）：落到这一页不算用户翻页。
    @State private var speechFollowJumpTarget: Int?
    /// 系统语音正在读的那一句（普通排版逐句高亮）；在线语音没有逐字回调时为 nil，高亮整段。
    @State private var speechSentenceRange: NSRange?
    /// 原书排版：这个阅读页已经接上正在进行的朗读（高亮、跟读）。
    @State private var epubSpeechAttached = false
    /// 刚开始 / 重新开始朗读的一小段时间里，阅读位置的变化是开始朗读自己造成的，不算用户翻页。
    @State private var speechFollowGraceUntil = Date.distantPast
    @State private var currentPage = 1
    @State private var totalPages = 1
    @State private var readerRenderRevision = 0
    @State private var isWaitingForNextChapter = false
    @State private var chapterTurnWait: Task<Void, Never>?
    @State private var isWaitingForChapterTurn = false
    @State private var chapterTurnToken = 0
    @State private var reviewPage: ReaderReviewPage?
    /// 书源相关的面板（登录、源变量、书籍变量、书籍详情、调试正文、应用内网页）：合成一个状态。
    @State private var sourceSheet: ReaderSourceSheet?
    @AppStorage("showsReviewBubbles") private var showsReviewBubbles = true
    @ObservedObject private var bubbleStyles = BubbleStyleStore.shared
    @ObservedObject private var highlightRules = ReaderHighlightStore.shared
    @State private var reviewError: String?
    @State private var chapterTurnDirection = 0
    @State private var isWaitingForPreviousChapter = false
    @State private var httpTTSEngines: [HttpTTS] = []
    @State private var resumesSpeechAfterChapterLoad = false
    @State private var progressSaveTask: Task<Void, Never>?
    @State private var progressSaveGeneration = 0
    @State private var speechStartGeneration = 0
    /// 定时关闭剩余分钟（计时在应用级会话里，关掉阅读页后照样生效）。
    private var speechTimerRemaining: Int { readAloud.sleepMinutesRemaining }
    /// 朗读面板 / 播放器 / 角色配音的显示状态（合成一个状态，阅读页少存几个属性）。
    @State private var speechUI = ReaderSpeechUIState()
    @AppStorage(ReaderTitleStyleStore.revisionKey) private var titleStyleRevision = 0
    @State private var isSavingBookmark = false
    @ScaledMetric(relativeTo: .body) private var toolbarIconSize = 21
    @AppStorage("textSize") private var fontSize = 20.0
    @AppStorage("letterSpacing") private var letterSpacing = 0.1
    @AppStorage("lineSpacingExtra") private var lineSpacing = 12.0
    @AppStorage("paragraphSpacing") private var paragraphSpacing = 2.0
    @AppStorage("paragraphIndent") private var paragraphIndent = "　　"
    @AppStorage("paddingLeft") private var paddingLeft = 16.0
    @AppStorage("paddingRight") private var paddingRight = 16.0
    @AppStorage("paddingTop") private var paddingTop = 6.0
    @AppStorage("paddingBottom") private var paddingBottom = 6.0
    @AppStorage("textBold") private var fontWeight = 0
    @AppStorage("textFont") private var fontPath = ""
    @AppStorage("titleMode") private var titleMode = 0
    @AppStorage("titleSize") private var titleSize = 0.0
    @AppStorage("titleTopSpacing") private var titleTopSpacing = 0.0
    @AppStorage("titleBottomSpacing") private var titleBottomSpacing = 0.0
    @AppStorage("titleColorHex") private var titleColorHex = ""
    @AppStorage("titleBold") private var titleBold = true
    @AppStorage(ReaderStylePreset.customBackgroundKey) private var customBackgroundHex = ReaderStylePreset.defaultCustomBackground
    @AppStorage(ReaderStylePreset.customForegroundKey) private var customForegroundHex = ReaderStylePreset.defaultCustomForeground
    @AppStorage(ReaderStylePreset.customDarkBackgroundKey) private var customDarkBackgroundHex = ReaderStylePreset.defaultCustomDarkBackground
    @AppStorage(ReaderStylePreset.customDarkForegroundKey) private var customDarkForegroundHex = ReaderStylePreset.defaultCustomDarkForeground
    @AppStorage(ReaderCustomThemeImage.lightUseKey) private var customUsesImage = false
    @AppStorage(ReaderCustomThemeImage.darkUseKey) private var customDarkUsesImage = false
    @State private var darkBackgroundImage: UIImage?
    @AppStorage("underlineMode") private var underlineMode = 0
    @AppStorage("headerPaddingBottom") private var headerPaddingBottom = 0.0
    @AppStorage("headerPaddingLeft") private var headerPaddingLeft = 16.0
    @AppStorage("headerPaddingRight") private var headerPaddingRight = 16.0
    @AppStorage("headerPaddingTop") private var headerPaddingTop = 0.0
    @AppStorage("footerPaddingBottom") private var footerPaddingBottom = 6.0
    @AppStorage("footerPaddingLeft") private var footerPaddingLeft = 16.0
    @AppStorage("footerPaddingRight") private var footerPaddingRight = 16.0
    @AppStorage("footerPaddingTop") private var footerPaddingTop = 6.0
    @AppStorage("showHeaderLine") private var showHeaderLine = false
    @AppStorage("showFooterLine") private var showFooterLine = true
    @AppStorage("tipHeaderLeft") private var tipHeaderLeft = 2
    @AppStorage("tipHeaderMiddle") private var tipHeaderMiddle = 0
    @AppStorage("tipHeaderRight") private var tipHeaderRight = 3
    @AppStorage("tipFooterLeft") private var tipFooterLeft = 1
    @AppStorage("tipFooterMiddle") private var tipFooterMiddle = 0
    @AppStorage("tipFooterRight") private var tipFooterRight = 6
    @AppStorage("headerMode") private var headerMode = 0
    @AppStorage("footerMode") private var footerMode = 0
    @AppStorage("readerTheme") private var theme = "wechat"
    @AppStorage("readerPreviousDayTheme") private var previousDayTheme = "wechat"
    @AppStorage("readerDarkTheme") private var darkTheme = "night"
    @AppStorage("readerFollowSystemDark") private var followSystemDark = false
    @AppStorage("readerFullScreenTurn") private var fullScreenTurn = false
    @AppStorage("readerSwipeUpExit") private var swipeUpExit = false
    @AppStorage("readerPullDownBookmark") private var pullDownBookmark = false
    @AppStorage("readerTextCenter") private var centerText = false
    @AppStorage("readerParagraphBlankLines") private var paragraphBlankLines = 0
    @AppStorage("readerTipCustomFont") private var tipCustomFont = false
    @AppStorage(ReaderTipLayoutStore.revisionKey) private var tipLayoutRevision = 0
    @State private var tipEditor = ReaderTipEditorState()
    /// 漫画 / 音频模式取不到内容、用户选了「按文本阅读」：本次按文本显示。
    @State private var readsModeAsText = false
    /// 音频模式已经自动开始朗读（只在打开时自动一次）。
    @State private var audioModeStarted = false
    @AppStorage("readerBackgroundRevision") private var backgroundRevision = 0
    @AppStorage(ReaderThemeLibrary.overridesKey) private var presetOverridesData = Data()
    @AppStorage(ReaderThemeLibrary.userThemesKey) private var userThemesData = Data()
    @AppStorage("autoReadSpeed") private var autoReadSpeed = 10
    @AppStorage("ttsFollowSys") private var ttsFollowSystem = false
    @AppStorage("ttsSpeechRate") private var ttsSpeechRate = 5
    @AppStorage("appTtsEngine") private var appTTSEngine = ""
    @AppStorage("systemTtsVoice") private var systemTTSVoice = ""
    @AppStorage("readAloudByPage") private var readAloudByPage = false
    @AppStorage("streamReadAloudAudio") private var streamReadAloudAudio = true
    @AppStorage("readAloudWakeLock") private var readAloudWakeLock = false
    @AppStorage("ignoreAudioFocus") private var ignoreAudioFocus = false
    @AppStorage("pauseReadAloudWhilePhoneCalls") private var pauseReadAloudWhilePhoneCalls = false
    @AppStorage("mediaButtonPerNext") private var mediaButtonPerNext = false
    @AppStorage("ttsTimer") private var ttsTimer = 0
    @AppStorage("readerFullJustify") private var fullJustify = true
    @AppStorage("readerKeepScreenOn") private var keepScreenOn = false
    @AppStorage("readerHideHomeIndicator") private var hideHomeIndicator = false
    @AppStorage("readerHideStatusBar") private var hideStatusBar = false
    @AppStorage("readerShowBrightness") private var showBrightness = true
    @AppStorage("readerBrightness") private var storedReaderBrightness = 0.0
    @AppStorage(ReaderSpeechKeys.highlightEnabled) private var speechHighlightEnabled = true
    @AppStorage(ReaderSpeechKeys.lightHighlight) private var speechHighlightLightHex = ReaderSpeechKeys.defaultLightHighlight
    @AppStorage(ReaderSpeechKeys.darkHighlight) private var speechHighlightDarkHex = ReaderSpeechKeys.defaultDarkHighlight
    @AppStorage(ContentSanitizer.chineseConverterKey) private var chineseConverterType = 0
    @AppStorage("readerUseBackgroundImage") private var useBackgroundImage = false
    @AppStorage("themeMode") private var themeMode = "0"
    @AppStorage("enableReadRecord") private var enableReadRecord = true
    @State private var pageAnimation: Int
    @AppStorage("screenOrientation") private var screenOrientation = "0"
    @AppStorage("clickActionTopLeft") private var clickActionTL = 2
    @AppStorage("clickActionTopCenter") private var clickActionTC = 2
    @AppStorage("clickActionTopRight") private var clickActionTR = 1
    @AppStorage("clickActionMiddleLeft") private var clickActionML = 2
    @AppStorage("clickActionMiddleRight") private var clickActionMR = 1
    @AppStorage("clickActionBottomLeft") private var clickActionBL = 2
    @AppStorage("clickActionBottomCenter") private var clickActionBC = 1
    @AppStorage("clickActionBottomRight") private var clickActionBR = 1


    nonisolated(unsafe) private static var lastCreation: (key: String, time: Date)?

    private static func markCreation(_ text: String, key: String) {
        let now = Date()
        if let last = lastCreation, last.key == key, now.timeIntervalSince(last.time) < 30 {
            lastCreation = (key, now)
            return
        }
        lastCreation = (key, now)
        LegadoCrashLog.mark(text)
    }

    init(book: Book, chapters: [BookChapter], initialIndex: Int, source: BookSource) {
        Self.markCreation("阅读页创建（书源）第 \(initialIndex) 章 / \(chapters.count)", key: book.bookUrl)
        _pageAnimation = State(initialValue: book.readConfig?.pageAnim.flatMap { $0 >= 0 ? $0 : nil }
            ?? Self.globalPageAnimation())
        _model = StateObject(wrappedValue: ReaderViewModel(
            book: book,
            chapters: chapters,
            initialIndex: initialIndex,
            source: source
        ))
    }

    init(book: Book, chapters: [BookChapter], initialIndex: Int, usesEPUBLayout: Bool = true) {
        // SwiftUI 每次刷新上层都会重新调用 init（模型只建一次），日志只记第一次，不刷屏。
        Self.markCreation("阅读页创建（本地）第 \(initialIndex) 章 / \(chapters.count)", key: book.bookUrl)
        self.usesEPUBLayout = usesEPUBLayout
        _pageAnimation = State(initialValue: book.readConfig?.pageAnim.flatMap { $0 >= 0 ? $0 : nil }
            ?? Self.globalPageAnimation())
        _model = StateObject(wrappedValue: ReaderViewModel(
            book: book,
            chapters: chapters,
            initialIndex: initialIndex
        ))
    }

    init(demoBook book: Book, chapters: [BookChapter], initialIndex: Int, content: String) {
        var readerChapters = chapters
        var readerInitialIndex = initialIndex
        var readerContent = content
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-uiScrollRegression") {
            readerChapters = (0..<80).map {
                BookChapter(url: "demo://scroll/\($0)", title: "第\($0 + 1)章 · 连续阅读", bookUrl: book.bookUrl, index: $0)
            }
            readerInitialIndex = 20
            if arguments.contains("-uiShortChapters") { readerContent = "短章正文，继续向下可以自然读到下一章。" }
        }
        #endif
        _pageAnimation = State(initialValue: book.readConfig?.pageAnim.flatMap { $0 >= 0 ? $0 : nil }
            ?? Self.globalPageAnimation())
        #if DEBUG
        if arguments.contains("-uiReaderFailure") {
            _model = StateObject(wrappedValue: ReaderViewModel(
                book: book, chapters: readerChapters, initialIndex: readerInitialIndex,
                source: BookSource(bookSourceUrl: "https://reader-failure.invalid", bookSourceName: "正文失败测试源"),
                service: ReaderFailureTestLoader()
            ))
            return
        }
        #endif
        _model = StateObject(wrappedValue: ReaderViewModel(
            demoBook: book,
            chapters: readerChapters,
            initialIndex: readerInitialIndex,
            content: readerContent
        ))
    }


    var body: some View {
        // 原书排版和统一排版用的是同一个阅读页：工具栏、目录、设置、主题都一样，只换正文区。
        textReaderBody
            // 原书排版：搜索结果、书签、进度条等跳到本章某个位置时，换算成比例让引擎翻过去。
            .onChange(of: readerJumpPosition) { position in
                guard usesOriginalEPUB, let position else { return }
                // 朗读跟读由引擎自己定位，不走这里。
                guard !speech.isActive else { return }
                let content = model.content as NSString
                let length = max(content.length, 1)
                let fraction = min(max(Double(position) / Double(length), 0), 1)
                // 文本章节和原书排版的文字基本一致：取这个位置开始的一小段原文，在引擎文字里找到同一处再跳，
                // 比按比例换算准（比例会被图片、标题、空行打乱）。
                var snippet = ""
                if position < content.length {
                    let paragraph = content.paragraphRange(for: NSRange(location: position, length: 0))
                    let end = min(NSMaxRange(paragraph), position + 16)
                    snippet = content.substring(with: NSRange(location: position, length: max(end - position, 0)))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let bridge = epubBridge
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    if snippet.count >= 4 {
                        bridge.reader?.go(toText: snippet, fraction: fraction)
                    } else {
                        bridge.reader?.go(toChapterProgression: fraction)
                    }
                }
            }
            // 原书排版的自动翻页：按「自动翻页速度」每屏停留的秒数翻下一页。
            .task(id: usesOriginalEPUB && isAutoReading) {
                guard usesOriginalEPUB, isAutoReading else { return }
                while !Task.isCancelled, isAutoReading {
                    try? await Task.sleep(nanoseconds: UInt64(max(autoReadSpeed, 1)) * 1_000_000_000)
                    // 菜单、目录、设置等面板打开时暂停（和文字阅读页一样按 pausesAutoReading 判断）。
                    guard !Task.isCancelled, isAutoReading, !pausesAutoReading else { continue }
                    await epubBridge.reader?.turn(1)
                }
            }
    }

    /// 修饰链分段并擦除类型：一整条 50 多个修饰符的链会让 SwiftUI 建视图时递归很深、
    /// 每层都复制整条链的值，主线程栈超过真机约 1MB 的上限而闪退。
    private var readerBodyStage1Content: some View {
        readerCanvas
        .preferredColorScheme(resolvedStyle.isDark ? .dark : .light)
        .readingTabBarHidden()
        .navigationBarBackButtonHidden(true)
        .background {
            ReaderInteractivePopEnabler()
                .frame(width: 0, height: 0)
        }
        .background {
            // 整页打开的阅读页（书源书、TXT、EPUB 都是）：从屏幕左边缘向右滑合上书，回到书架。
            ReaderEdgeSwipeDismiss(
                isEnabled: !tipEditor.editing && !speechUI.showsPanel && !showsAddToShelfPrompt,
                bookURL: book.bookUrl,
                coverAddress: book.displayCoverUrl,
                canClose: { edgeSwipeCanClose() },
                close: { closeReaderWithoutAnimation() }
            )
            .frame(width: 0, height: 0)
        }
        .background {
            // 告诉开书动画「第一页已经能看了」：动画等到这时才截正文、拿掉动画层，中间显示加载中，不露空白页。
            ReaderOpenReadyProbe(ready: openReady).frame(width: 0, height: 0)
        }
        .statusBarHidden(hideStatusBar)
        // 编辑页眉页脚时，屏幕边缘的系统手势（下拉通知中心、上滑回主屏）先让给组件拖动。
        .readerDefersSystemGestures(tipEditor.editing)
        .readingHomeIndicatorHidden(hideHomeIndicator)
        .overlay(alignment: .top) {
            if showsReaderMenu {
                VStack(spacing: 0) {
                    readerTopChrome
                    if showsBookActions {
                        // 参考应用：卡片从右上角的封面按钮处缩放 + 淡入展开，收起时缩回按钮；整张卡片作为一层动画，
                        // 不再从顶部滑下（之前图标先出现、底板后出现，收起时还会在左上角留下残影）。
                        bookActionsCard
                            .compositingGroup()
                            .transition(.scale(scale: 0.72, anchor: .topTrailing).combined(with: .opacity))
                            .zIndex(1)
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    private var readerBodyStage1: AnyView { AnyView(readerBodyStage1Content) }

    /// 修饰链分段并擦除类型：一整条 50 多个修饰符的链会让 SwiftUI 建视图时递归很深、
    /// 每层都复制整条链的值，主线程栈超过真机约 1MB 的上限而闪退。
    private var readerBodyStage2Content: some View {
        readerBodyStage1
        .overlay(alignment: .top) {
            if let readerNotice = autoSourceNotice ?? readerNotice {
                Text(readerNotice)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(readerChromeTint)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background { readerGlass(Capsule()) }
                    .padding(.top, showsReaderMenu ? 64 : 12)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.2), value: autoSourceNotice ?? readerNotice)
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: showsBookActions)
        // 「无动画」翻页时菜单也不做淡入淡出：以前点一下会看到半透明的顶栏、底栏残影。
        .animation(pageAnimation == 4 ? nil : .easeOut(duration: 0.22), value: showsReaderMenu)
        .onAppear {
            LegadoCrashLog.mark("阅读页出现 翻页 \(pageAnimation) 主题 \(theme) 方向 \(screenOrientation) 亮度 \(storedReaderBrightness) 简繁 \(chineseConverterType)")
            ReaderSpeechRate.migrateFollowSystem()
            activity.beginReading(book)
            // 自动接续阅读：只记书架上的书（预览、演示阅读页不记）。
            if library.books.contains(where: { $0.bookUrl == book.bookUrl }) { ReaderAutoResume.readerOpened(book) }
            // 正在后台朗读这本书（之前关掉了阅读页）：接过朗读，不重新开始。
            readAloud.readerAppeared(bookUrl: book.bookUrl, model: usesOriginalEPUB ? nil : model,
                                     bridge: usesOriginalEPUB ? epubBridge : nil)
            // 别的书正在后台朗读：不接管它的锁屏切章（这本书开始朗读时再接管）。
            if !speech.isActive || readAloud.book?.bookUrl == book.bookUrl { installSpeechCallbacks() }
            UIDevice.current.isBatteryMonitoringEnabled = true
            brightnessBeforeReading = Double(UIScreen.main.brightness)
            if storedReaderBrightness > 0.05 {
                followsSystemBrightness = false
                readerBrightness = storedReaderBrightness
                UIScreen.main.brightness = CGFloat(storedReaderBrightness)
            } else {
                readerBrightness = brightnessBeforeReading
            }
            backgroundImage = ReaderBackgroundStore.load()
            darkBackgroundImage = ReaderCustomThemeImage.load(dark: true)
            LegadoCrashLog.mark("背景图已读取")
            loadEPUBBookDirection()
            ReaderScreenOrientation.apply(screenOrientation)
            LegadoCrashLog.mark("屏幕方向已设置")
            Task { await loadHTTPEngines() }
            Task { await autoChangeSourceIfUnavailable() }
            if ProcessInfo.processInfo.arguments.contains("-uiDemoBookmarks") {
                showsBookmarks = true
            }
            if ProcessInfo.processInfo.arguments.contains("-uiDemoReaderMenu") {
                showsReaderMenu = true
            }
            if ProcessInfo.processInfo.arguments.contains("-uiDemoReaderStyle") {
                DispatchQueue.main.async { showsStyleControls = true }
            }
        }
        .alert("加入书架", isPresented: $showsAddToShelfPrompt) {
            Button("不加入", role: .cancel) { dismiss() }
            Button("加入书架") {
                let current = book
                Task {
                    await library.addOrUpdate(current)
                    // 加入后再存一次当前进度（此时书已在书架上，进度直接写进书架）。
                    saveProgress(immediate: true)
                    dismiss()
                }
            }
        } message: {
            Text("将《\(book.name)》加入书架？")
        }
        .onDisappear {
            ReaderAutoResume.readerClosed(book)
            model.cancelPreload()
            isAutoReading = false
            UIApplication.shared.isIdleTimerDisabled = false
            saveProgress(immediate: true)
            ReaderScreenOrientation.restoreApplicationDefault()
            activity.cancelReading(book)
            UIDevice.current.isBatteryMonitoringEnabled = false
            if !followsSystemBrightness {
                UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
            }
            if !speech.isActive || readAloud.book?.bookUrl == book.bookUrl {
                speech.onNextChapter = nil
                speech.onPreviousChapter = nil
                speech.onSpokenRange = nil
                speech.onRemoteStop = nil
            }
            // 正在朗读：不停，交给应用级会话在后台接着读（锁屏、全局播放条可以控制、回到书里）。
            readAloud.savesProgressWhileAttached = false
            readAloud.readerDisappeared(
                bookUrl: book.bookUrl,
                pageEnd: readAloudByPage && !usesOriginalEPUB && readerPageRanges.indices.contains(speechPageIndex)
                    ? NSMaxRange(readerPageRanges[speechPageIndex]) : nil)
        }
    }

    private var readerBodyStage2: AnyView { AnyView(readerBodyStage2Content) }

    /// 修饰链分段并擦除类型：一整条 50 多个修饰符的链会让 SwiftUI 建视图时递归很深、
    /// 每层都复制整条链的值，主线程栈超过真机约 1MB 的上限而闪退。
    private var readerBodyStage3Content: some View {
        readerBodyStage2
        .overlay(alignment: .bottom) {
            if showsReaderMenu {
                Group {
                    if showsQuickStyle {
                        readerQuickStyleChrome
                    } else if appTheme.customization?.readerBarStyle == .chat {
                        readerChatBottomChrome
                    } else {
                        readerBottomChrome
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay { readerSpeechOverlay }
        .dismissesSheetOnOutsideTap(Binding(
            get: { showsStyleControls || showsReaderSettings || quickStyleDestination != nil },
            set: { shown in
                if !shown {
                    showsStyleControls = false
                    showsReaderSettings = false
                    quickStyleDestination = nil
                }
            }
        ))
        .onChange(of: showsReaderMenu) { shown in
            if !shown {
                showsQuickStyle = false
                showsBookActions = false
            }
        }
        .fullScreenCover(isPresented: Binding(get: { speechUI.showsPlayer && !audioPlayerInline },
                                              set: { speechUI.showsPlayer = $0 })) { readerSpeechPlayer }
        .sheet(isPresented: $speechUI.showsRoles) {
            ReaderRoleDubbingSheet(bookName: model.book.name) { restartSpeechAtCurrentParagraph() }
        }
        .sheet(item: $quickStyleDestination) { destination in
            quickStyleSheet(destination).readerPanelAppearance(followsPanelTheme).readerGlassSheet(!followsPanelTheme)
        }
        .sheet(isPresented: $showsTableOfContents) { tableOfContents.readerPanelAppearance(followsPanelTheme).readerGlassSheet(!followsPanelTheme) }
        .sheet(isPresented: $showsBookmarks) { bookmarksSheet.readerPanelAppearance(followsPanelTheme).readerGlassSheet(!followsPanelTheme) }
        .fullScreenCover(item: $previewImage) { item in ReaderImagePreview(url: item.url) }
        .sheet(item: $reviewPage) { page in
            ReaderReviewSheet(page: page)
        }
    }

    private var readerBodyStage3: AnyView { AnyView(readerBodyStage3Content) }

    /// 修饰链分段并擦除类型：一整条 50 多个修饰符的链会让 SwiftUI 建视图时递归很深、
    /// 每层都复制整条链的值，主线程栈超过真机约 1MB 的上限而闪退。
    private var readerBodyStage4Content: some View {
        readerBodyStage3
        .alert("打不开段评", isPresented: Binding(get: { reviewError != nil }, set: { if !$0 { reviewError = nil } })) {
            Button("好", role: .cancel) { reviewError = nil }
        } message: {
            Text(reviewError ?? "")
        }
        .sheet(item: $illustrationChapter) { chapter in
            EPUBIllustrationsView(book: book, chapter: chapter)
        }
        .sheet(isPresented: $showsAutoReadControls) { autoReadControls.readerPanelAppearance(followsPanelTheme).readerGlassSheet(!followsPanelTheme) }
        .sheet(isPresented: $showsStyleControls) { styleControls.readerPanelAppearance(followsPanelTheme).readerGlassSheet(!followsPanelTheme) }
        .sheet(isPresented: $showsContentSearch) { contentSearchSheet.readerPanelAppearance(followsPanelTheme).readerGlassSheet(!followsPanelTheme) }
        .sheet(item: $sourceSwitchBook) { currentBook in
            ReadingNavigationStack {
                SourceSwitchView(
                    book: currentBook,
                    sources: sourceLibrary.sources,
                    sourceLibrary: sourceLibrary,
                    onDeletedCurrent: { autoChangeSource(.deletedCurrent) }
                ) { report, source in
                    Task { await commitSourceSwitch(report, source: source) }
                }
            }
        }
        .sheet(isPresented: $showsCacheSheet) {
            if let source = currentSource {
                ReaderCacheSheet(book: model.book, source: source, chapters: model.chapters, currentIndex: model.currentIndex)
                    .readingPresentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: $showsReplaceRules, onDismiss: {
            // 在规则管理里改了规则：就地重新净化本章（原书排版由引擎按新规则重新排版，见 epubPaneStyle.textTransform）。
            guard replaceRules.rules != replaceRulesSnapshot else { return }
            Task { await applyReplaceRulesInPlace() }
        }) {
            ReadingNavigationStack { ReplaceRuleManagementView() }
                .onAppear { replaceRulesSnapshot = replaceRules.rules }
        }
    }

    private var readerBodyStage4: AnyView { AnyView(readerBodyStage4Content) }

    /// 修饰链分段并擦除类型：一整条 50 多个修饰符的链会让 SwiftUI 建视图时递归很深、
    /// 每层都复制整条链的值，主线程栈超过真机约 1MB 的上限而闪退。
    private var readerBodyStage5Content: some View {
        readerBodyStage4
        .sheet(item: $quickReplacePick) { pick in
            ReaderQuickReplaceSheet(pick: pick, bookName: model.book.name, sourceURL: model.book.origin,
                                    rulesDisabled: !model.usesReplaceRules,
                                    makeRule: { replaceRules.newRule() }) { rule in
                let saved = await replaceRules.save(rule)
                if saved { await applyReplaceRulesInPlace() }
                return saved ? nil : (replaceRules.notice?.detail ?? "保存失败")
            }
        }
        .sheet(isPresented: $showsReaderSettings) { readerSettings.readerPanelAppearance(followsPanelTheme).readerGlassSheet(!followsPanelTheme) }
        .sheet(item: $sourceSheet, onDismiss: { retryChapterAfterLoginIfNeeded() }) { sheet in sourceSheetView(sheet) }
        .onChange(of: model.staleTOCRevalidationRequest) { _ in
            // 连续多章正文失败：目录网址可能过期了，重取一次目录再重试本章（每次打开书最多一次）。
            refreshTableOfContents(retryFailedChapter: true)
        }
        .sheet(isPresented: $showsClickActionSettings) { clickActionSettings }
        .sheet(isPresented: $showsContentEditor) { contentEditor }
        .task(id: model.chapterLoadGeneration) {
            isWaitingForNextChapter = false
            isWaitingForPreviousChapter = false
            // 换了章（朗读会话接着读下一章也会换）：上一章「第一段只读本页部分」的记录作废。
            if speechUI.firstSegmentStart != nil, !resumesSpeechAfterChapterLoad { speechUI.firstSegmentStart = nil }
            let needsInitialPosition = !model.hasLoadedCurrentChapter
            if let pending = progressSaveTask {
                let pendingGeneration = progressSaveGeneration
                await pending.value
                // A newer page callback may have scheduled another save while
                // this chapter task was waiting. Never erase that newer task's
                // handle, or a subsequent chapter transition could skip it.
                if progressSaveGeneration == pendingGeneration {
                    progressSaveTask = nil
                }
            }
            readerJumpPosition = nil
            readerPageRanges = []
            if needsInitialPosition { readerPosition = model.requestedPosition }
            LegadoCrashLog.mark("开始读取正文 第 \(model.currentIndex) 章")
            await model.load(rules: model.usesReplaceRules ? replaceRules.rules : [], prefetchNextChapter: true)
            LegadoCrashLog.mark("正文读取完成 \(model.content.utf16.count) 字符")
            guard !Task.isCancelled else { return }
            if needsInitialPosition {
                readerPosition = pageAnimation == 3
                    ? continuousPosition(model.requestedPosition, content: model.content)
                    : min(model.requestedPosition, max(model.content.utf16.count - 1, 0))
            }
            if let chapter = model.currentChapter {
                await library.updateProgress(for: book, chapter: chapter, position: readerPosition)
            }
            if resumesSpeechAfterChapterLoad, !model.content.isEmpty {
                resumesSpeechAfterChapterLoad = false
                startConfiguredSpeech()
            }
            // 音频模式（参考应用）：正文不是音频地址时用朗读引擎读出来，打开即进入播放页并开始朗读。
            if model.isAudioBook, !readsModeAsText, !audioModeStarted,
               model.currentMediaURL == nil, !model.content.isEmpty {
                audioModeStarted = true
                // 播放页已经直接盖在正文上（audioPlayerInline），这里只开始朗读。
                if !speech.isActive { startConfiguredSpeech() }
            }
        }
        .task(id: "\(model.chapterLoadGeneration):\(pageAnimation == 3):\(model.hasLoadedCurrentChapter):\(model.scrollRevision)") {
            guard pageAnimation == 3 else { return }
            await model.prepareContinuousReading(rules: model.usesReplaceRules ? replaceRules.rules : [])
        }
        .onAppear { updateIdleTimer() }
    }

    private var readerBodyStage5: AnyView { AnyView(readerBodyStage5Content) }

    /// 修饰链分段并擦除类型：一整条 50 多个修饰符的链会让 SwiftUI 建视图时递归很深、
    /// 每层都复制整条链的值，主线程栈超过真机约 1MB 的上限而闪退。
    private var readerBodyStage6Content: some View {
        readerBodyStage5
        .onChange(of: keepScreenOn) { _ in
            updateIdleTimer()
        }
        .onChange(of: adjacentReadiness) { _ in
            if model.isContinuationWindowReady, isWaitingForNextChapter {
                isWaitingForNextChapter = false
                readerRenderRevision &+= 1
            }
            if model.isPreviousWindowReady, isWaitingForPreviousChapter {
                advanceToPreparedPreviousChapter()
            }
        }
        .onChange(of: isAutoReading) { _ in
            updateIdleTimer()
        }
        .onChange(of: speech.isSpeaking) { _ in
            updateIdleTimer()
            if usesOriginalEPUB, !speech.isActive, !epubSpeech.pendingRestart {
                epubBridge.reader?.setSpeechHighlight(spine: epubSpeech.spine, range: nil)
            }
            if !speech.isActive { endSpeechFollow() }
            // 朗读（重新）开口时把原书排版的高亮、页面对上正在读的段落（重新打开书接着读时也一样）。
            if usesOriginalEPUB, speech.isSpeaking, isReadingThisBookAloud { followEPUBSpeech(segment: speech.currentSegmentIndex) }
        }
        .onChange(of: readerPosition) { position in
            noteTextSpeechFollowPosition(position)
        }
        .onChange(of: speechFollowSuspended) { suspended in
            readAloud.savesProgressWhileAttached = suspended && isReadingThisBookAloud
        }
        .onChange(of: speech.currentSegmentIndex) { index in
            speechSentenceRange = nil
            // 后台在读别的书：不拿那本书的段落来高亮、翻这本书的页。
            guard isReadingThisBookAloud else { return }
            if usesOriginalEPUB {
                followEPUBSpeech(segment: index)
                return
            }
            guard model.paragraphs.indices.contains(index), !readAloudByPage else { return }
            // 用户翻到别的页在看：不拉回来（高亮照样跟着朗读走）。
            guard !speechFollowSuspended else { return }
            // 第一段只读本页部分时跳到本页页首，不翻回上一页。
            let target = speechUI.firstSegmentParagraph == index && speechUI.firstSegmentStart != nil
                ? speechUI.firstSegmentStart! : model.paragraphs[index].id
            // 朗读的这一段已经在屏幕上：不用跳（跳一下会把页面对齐到段首，看起来像被拉了一下）。
            if pageAnimation != 3, isTextPositionVisible(target) { return }
            readerJumpPosition = nil
            speechFollowJumpTarget = target
            DispatchQueue.main.async { readerJumpPosition = target }
        }
        .onChange(of: readAloudByPage) { _ in
            restartSpeechAfterReaderLayoutChange()
        }
        .onChange(of: ttsSpeechRate) { rate in
            // 设置页里改语速：正在朗读时立即生效（系统语音从当前句重读，在线朗读从下一段起）。
            if speech.isActive { speech.updateRate(followsSystem: ttsFollowSystem, rate: rate) }
        }
        .onChange(of: ttsFollowSystem) { follows in
            if speech.isActive { speech.updateRate(followsSystem: follows, rate: ttsSpeechRate) }
        }
    }

    private var readerBodyStage6: AnyView { AnyView(readerBodyStage6Content) }

    /// 修饰链分段并擦除类型：一整条 50 多个修饰符的链会让 SwiftUI 建视图时递归很深、
    /// 每层都复制整条链的值，主线程栈超过真机约 1MB 的上限而闪退。
    private var readerBodyStage7Content: some View {
        readerBodyStage6
        .onChange(of: model.content) { _ in applyPendingSearchJump() }
        .onChange(of: storedReaderBrightness) { value in
            // 阅读设置「显示 › 屏幕设置 › 亮度」：0 表示跟随系统。
            if value > 0.05 {
                followsSystemBrightness = false
                readerBrightness = value
                UIScreen.main.brightness = CGFloat(value)
            } else if !followsSystemBrightness {
                followsSystemBrightness = true
                UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
                readerBrightness = brightnessBeforeReading
            }
        }
        .onChange(of: chineseConverterType) { _ in
            Task { await applyReplaceRulesInPlace() }
        }
        .onChange(of: readAloudWakeLock) { _ in
            updateIdleTimer()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                if !followsSystemBrightness {
                    UIScreen.main.brightness = CGFloat(readerBrightness)
                }
                activity.beginReading(book)
            } else {
                isAutoReading = false
                if !followsSystemBrightness {
                    UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
                }
                saveProgress(immediate: true)
                activity.cancelReading(book)
            }
        }
        .onChange(of: screenOrientation) { value in
            ReaderScreenOrientation.apply(value)
        }
        .onChange(of: backgroundRevision) { _ in
            // 阅读设置里换了 / 删了背景图，或套用了带背景图的主题。
            backgroundImage = ReaderBackgroundStore.load()
            darkBackgroundImage = ReaderCustomThemeImage.load(dark: true)
        }
        .onChange(of: themeMode) { _ in
            isAutoReading = false
            readerJumpPosition = nil
            currentPage = 1
            totalPages = 1
        }
    }

    private var readerBodyStage7: AnyView { AnyView(readerBodyStage7Content) }

    /// 修饰链分段并擦除类型：一整条 50 多个修饰符的链会让 SwiftUI 建视图时递归很深、
    /// 每层都复制整条链的值，主线程栈超过真机约 1MB 的上限而闪退。
    private var readerBodyStage8Content: some View {
        readerBodyStage7
        .onChange(of: pageAnimation) { value in
            isAutoReading = false
            saveProgress(immediate: true)
            // 原书排版换翻页方式时引擎自己保留阅读锚点；这里再按文字位置跳一次反而会跳到近似位置。
            if !usesOriginalEPUB { readerJumpPosition = readerPosition }
            currentPage = 1
            totalPages = 1
            UserDefaults.standard.set(value, forKey: "pageAnim")
            let updatedBook = model.useGlobalPageAnimation()
            Task { await library.addOrUpdate(updatedBook) }
        }
    }

    private var readerBodyStage8: AnyView { AnyView(readerBodyStage8Content) }

    private var textReaderBody: some View {
        readerBodyStage8
    }


    /// 音频模式（参考应用）：一打开就是播放页，不先露出正文。正文仍在下面排版（按页朗读要用分页），
    /// 只是被播放页整个盖住；本章确实没有内容时让出位置给「没有找到音频」提示。
    private var audioPlayerInline: Bool {
        model.isAudioBook && !readsModeAsText && model.currentMediaURL == nil
            && !(model.hasLoadedCurrentChapter && model.content.isEmpty && !model.isLoading)
    }

    private var readerCanvas: some View {
        ZStack {
            AnyView(readerContent)
            readerMenuDismissOverlay
            if audioPlayerInline {
                readerSpeechPlayer
                    .overlay(alignment: .center) {
                        if model.content.isEmpty {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("正在加载音频").font(.footnote)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                            .allowsHitTesting(false)
                        }
                    }
                    .zIndex(5)
            }
        }
        .background {
            ZStack {
                backgroundColor
                if let backgroundImage = activeBackgroundImage {
                    Image(uiImage: backgroundImage)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .ignoresSafeArea()
        }
    }

    @ViewBuilder private var readerContent: some View {
        if usesOriginalEPUB {
            // 页眉页脚由引擎画在每一页里（随页面一起翻），这里不再单独放页眉页脚栏。
            // 编辑页眉页脚时盖上和文字阅读页同一个拖动编辑层（页眉、页脚两行的位置由引擎的页面几何给出）。
            epubOriginalPane
                .ignoresSafeArea()
                .overlay { if tipEditor.editing { readerTipCanvasLayer } }
                .sheet(isPresented: $tipEditor.showsAdd) {
                    ReaderTipAddSheet(firstPage: tipEditor.firstPage) { kind in addTipComponent(kind) }
                        .readingLivePreviewSheet()
                        .readerGlassSheet(!followsPanelTheme)
                }
                .sheet(item: $tipEditor.editingComponent) { component in
                    ReaderTipTextEditor(component: component) { text in
                        mutateTipLayout { items in
                            if let index = items.firstIndex(where: { $0.id == component.id }) { items[index].text = text }
                        }
                    }
                }
        } else if let mediaURL = model.currentMediaURL {
            // 短剧 / 漫剧 / 听书：正文是一个播放地址，直接播放，下面是选集。
            ReaderMediaChapterView(
                url: mediaURL,
                headers: model.mediaHeaders,
                bookName: book.name,
                title: model.title,
                isAudio: model.isAudioBook,
                chapters: model.chapters,
                currentIndex: model.currentIndex,
                canGoPrevious: model.canGoPrevious,
                canGoNext: model.canGoNext,
                onPrevious: { moveChapter(-1) },
                onNext: { moveChapter(1) },
                onSelect: { index in selectMediaEpisode(index) },
                onMenu: { showsReaderMenu.toggle() }
            )
            .transition(.opacity)
        } else if model.isComicBook && !readsModeAsText {
            // 漫画模式：图片铺满宽度连续滚动；本章没有图片时提示，可重试、换源或按文本阅读。
            ReaderComicChapterView(
                images: model.currentComicImages,
                headers: model.mediaHeaders,
                title: model.title,
                chapterKey: model.currentIndex,
                isLoading: model.isLoading,
                loaded: model.hasLoadedCurrentChapter,
                errorText: model.currentChapterError,
                canGoPrevious: model.canGoPrevious,
                canGoNext: model.canGoNext,
                canChangeSource: model.canEditContent,
                onPrevious: { moveChapter(-1) },
                onNext: { moveChapter(1) },
                onRetry: retryCurrentChapterForMode,
                onChangeSource: openSourceSwitch,
                onReadAsText: switchModeToText,
                onMenu: { showsReaderMenu.toggle() }
            )
            .transition(.opacity)
        } else if (model.isVideoBook || (model.isAudioBook && model.content.isEmpty)) && !readsModeAsText && model.hasLoadedCurrentChapter && !model.isLoading {
            // 音频 / 短剧模式但本章不是播放地址：提示这本书没有这个模式，可重试、换源或按文本阅读。
            ReaderModeUnavailableView(
                title: model.isAudioBook ? "没有找到音频" : "没有找到视频",
                message: model.currentChapterError
                    ?? (model.isAudioBook ? "本章没有取到可以朗读的内容。"
                                          : "本章未能解析到视频地址，这本书可能没有短剧版本。"),
                canChangeSource: model.canEditContent,
                alternativeTitle: "按文本阅读",
                onRetry: retryCurrentChapterForMode,
                onChangeSource: openSourceSwitch,
                onAlternative: switchModeToText
            )
            .overlay(alignment: .topLeading) {
                Button { showsReaderMenu.toggle() } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(.white.opacity(0.8)).padding(16)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("阅读菜单")
            }
            .transition(.opacity)
        } else if pageAnimation != 3,
           (model.isLoading && model.content.isEmpty) || (model.content.isEmpty && !model.hasLoadedCurrentChapter) {
            ReaderDelayedAppear(delay: 0.35) {
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在打开本章")
                        .font(.subheadline.weight(.medium))
                    Text(model.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(foregroundColor)
            .background(backgroundColor.ignoresSafeArea())
            .contentShape(Rectangle())
            .onTapGesture { showsReaderMenu.toggle() }
            .transition(.opacity)
        } else if pageAnimation != 3, model.content.isEmpty && model.hasLoadedCurrentChapter {
            VStack(spacing: 18) {
                Image(systemName: "text.page.slash").font(.largeTitle)
                Text(model.currentChapterError == nil ? "正文为空" : "本章加载失败").font(.title3.weight(.semibold))
                Text(model.currentChapterError ?? "本章暂无正文。")
                    .font(.subheadline).multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                readerRecoveryActions
                Button("打开阅读菜单") { showsReaderMenu = true }
                    .accessibilityIdentifier("reader.failureMenu")
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(foregroundColor)
            .background(backgroundColor.ignoresSafeArea())
        } else {
            VStack(spacing: 0) {
                if headerVisible || tipEditor.editing { readerTipBar(isHeader: true) }
                readerSurface
                if footerVisible || tipEditor.editing { readerTipBar(isHeader: false) }
            }
            .coordinateSpace(name: ReaderTipCanvasView.space)
            .onPreferenceChange(ReaderTipBandFrameKey.self) { frames in
                Task { @MainActor in
                    if tipEditor.bandFrames != frames { tipEditor.bandFrames = frames }
                }
            }
            .overlay { readerTipCanvasLayer }
            .sheet(isPresented: $tipEditor.showsAdd) {
                ReaderTipAddSheet(firstPage: tipEditor.firstPage) { kind in addTipComponent(kind) }
                    .readingLivePreviewSheet()
                    .readerGlassSheet(!followsPanelTheme)
            }
            .sheet(item: $tipEditor.editingComponent) { component in
                ReaderTipTextEditor(component: component) { text in
                    mutateTipLayout { items in
                        if let index = items.firstIndex(where: { $0.id == component.id }) { items[index].text = text }
                    }
                }
            }
            .frame(maxWidth: readingColumnMaxWidth)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottom) {
                if let error = model.currentChapterError, !showsReaderMenu {
                    VStack(spacing: 10) {
                        Text(model.content.isEmpty ? "本章加载失败" : "本章加载不完整").font(.subheadline.weight(.semibold))
                        Text(error).font(.caption).lineLimit(2).multilineTextAlignment(.center)
                        readerRecoveryActions
                        Button("打开阅读菜单") { showsReaderMenu = true }
                            .accessibilityIdentifier("reader.failureMenu")
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(foregroundColor)
                    .background(backgroundColor)
                }
            }
        }
    }

    private var readerRecoveryActions: some View {
        HStack(spacing: 16) {
            Button {
                Task {
                    if pageAnimation == 3, model.scrollChapters.contains(where: { $0.id == model.currentIndex }) {
                        await model.retryContinuousChapter(index: model.currentIndex, rules: model.usesReplaceRules ? replaceRules.rules : [])
                    } else {
                        await model.load(rules: model.usesReplaceRules ? replaceRules.rules : [], forceRefresh: true)
                    }
                }
            } label: {
                Label(model.scrollRetries.contains(model.currentIndex) ? "重试中…" : "重试本章", systemImage: "arrow.clockwise")
            }
            .disabled(model.isLoading || model.scrollRetries.contains(model.currentIndex))
            .accessibilityIdentifier("reader.retryChapter")
            if model.canEditContent {
                Button(action: openSourceSwitch) {
                    Label("换源", systemImage: "arrow.triangle.2.circlepath")
                }
                .accessibilityIdentifier("reader.failureChangeSource")
            }
            if let source = sourceLoginTarget {
                Button {
                    showsReaderMenu = false
                    openSourceLogin(source)
                } label: {
                    Label("登录", systemImage: "person.badge.key")
                }
                .accessibilityIdentifier("reader.failureLogin")
            }
        }
        .readingSecondaryButtonStyle()
    }

    /// 漫画 / 音频模式下的「重试」：强制重新获取本章。
    private func retryCurrentChapterForMode() {
        Task {
            if pageAnimation == 3, model.scrollChapters.contains(where: { $0.id == model.currentIndex }) {
                await model.retryContinuousChapter(index: model.currentIndex, rules: model.usesReplaceRules ? replaceRules.rules : [])
            } else {
                await model.load(rules: model.usesReplaceRules ? replaceRules.rules : [], forceRefresh: true)
            }
        }
    }

    /// 这本书没有当前模式的内容：改回文本模式（书架里的类型一起改），本次直接按文本显示。
    private func switchModeToText() {
        readsModeAsText = true
        var updated = library.books.first(where: { $0.bookUrl == book.bookUrl }) ?? book
        updated.type = (updated.typeFlags & ~(4 | 32 | 64)) | 8
        Task { await library.addOrUpdate(updated) }
    }

    private func openSourceSwitch() {
        stopSpeechIfNeeded()
        isAutoReading = false
        saveProgress(immediate: true)
        showsReaderMenu = false
        sourceSwitchBook = model.bookForSourceSwitch(position: readerPosition)
    }

    @ViewBuilder private var readerSurface: some View {
        if pageAnimation == 3 {
            ReaderScrollView(
                configuration: readerTextConfiguration,
                chapters: model.scrollChapters,
                resetID: model.scrollRevision,
                activeIndex: model.currentIndex,
                loadingAhead: model.isLoadingScrollAhead,
                loadingBehind: model.isLoadingScrollBehind,
                onNeedChapters: { direction in
                    Task { await model.extendContinuousReading(direction: direction, rules: model.usesReplaceRules ? replaceRules.rules : []) }
                },
                onPositionChanged: { index, position in
                    if index != model.currentIndex {
                        saveProgress(immediate: true)
                        model.updateContinuousPosition(chapter: index)
                        readerJumpPosition = nil
                    }
                    let resolved = min(max(position, 0), model.content.utf16.count)
                    if readerPosition != resolved { readerPosition = resolved }
                },
                onRetainChapters: { model.retainContinuousChapters($0) }
            )
        } else {
            readerTextConfiguration
        }
    }

    private var readerTextConfiguration: ReaderTextView {
        ReaderTextView(
            text: readerDisplayText,
            title: model.title,
            previousTitle: pageAnimation == 3 ? model.previousTitle : nil,
            previousText: pageAnimation == 3 ? model.previousContent : "",
            isPreviousReady: pageAnimation == 3 && model.isPreviousWindowReady,
            continuationTitle: pageAnimation == 3 ? model.continuationTitle : nil,
            continuationText: pageAnimation == 3 ? model.continuationContent : "",
            isContinuationReady: pageAnimation == 3 && model.isContinuationWindowReady,
            isVolume: model.currentChapter?.isVolume == true,
            fontSize: fontSize,
            fontPath: fontPath,
            letterSpacing: letterSpacing,
            lineSpacing: lineSpacing,
            paragraphSpacing: paragraphSpacing,
            paragraphIndent: paragraphIndent,
            paddingLeft: paddingLeft,
            paddingRight: paddingRight,
            paddingTop: paddingTop,
            paddingBottom: paddingBottom,
            headerInset: 0,
            footerInset: 0,
            fontWeight: fontWeight,
            titleMode: titleMode,
            titleSize: titleSize,
            titleTopSpacing: titleTopSpacing,
            titleBottomSpacing: titleBottomSpacing,
            underlineMode: underlineMode,
            isSelectable: false,
            fullJustify: fullJustify,
            pageAnimation: pageAnimation,
            isEInkMode: themeMode == "3",
            clickActions: clickActions,
            backgroundColor: activeBackgroundImage == nil ? resolvedStyle.background : .clear,
            foregroundColor: resolvedStyle.foreground,
            requestedPosition: pageAnimation == 3 ? readerPosition : model.requestedPosition,
            jumpPosition: readerJumpPosition,
            renderRevision: readerRenderRevision,
            readerPosition: $readerPosition,
            pageRanges: $readerPageRanges,
            currentPage: $currentPage,
            totalPages: $totalPages,
            isAutoReading: isAutoReading,
            isAutoReadPaused: pausesAutoReading,
            isLoadingNextChapter: isWaitingForNextChapter || isWaitingForChapterTurn,
            secondsPerScreen: Double(autoReadSpeed),
            onReachedEnd: { boundaryPosition in
                if pageAnimation == 3 {
                    requestNextChapter()
                    return
                }
                if model.canGoNext {
                    turnChapterWhenReady(direction: 1, boundaryPosition: boundaryPosition)
                } else {
                    isAutoReading = false
                }
            },
            onReachedStart: { boundaryPosition in
                if pageAnimation == 3 {
                    requestPreviousChapter()
                    return
                }
                guard model.canGoPrevious else { return }
                turnChapterWhenReady(direction: -1, boundaryPosition: boundaryPosition)
            },
            onEnteredPrevious: { position in
                guard pageAnimation == 3, model.canGoPrevious, model.hasPreviousWindow else { return }
                saveProgress(immediate: true)
                readerPosition = continuousPosition(position, content: model.previousContent)
                readerJumpPosition = nil
                model.promotePrevious(position: readerPosition)
            },
            onEnteredContinuation: { position in
                guard pageAnimation == 3, model.canGoNext, model.hasContinuationWindow else { return }
                saveProgress(immediate: true)
                readerPosition = continuousPosition(position, content: model.continuationContent)
                readerJumpPosition = nil
                model.promoteContinuation(position: readerPosition)
            },
            onDeferredRender: { readerRenderRevision &+= 1 },
            onCancelNextLoading: {
                isWaitingForNextChapter = false
                chapterTurnWait?.cancel()
                chapterTurnWait = nil
                isWaitingForChapterTurn = false
            },
            onPageChanged: pageDidChange,
            onTapAction: handleTapAction,
            titleColor: titleColorHex.isEmpty ? nil : UIColor(readerHex: titleColorHex),
            titleBold: titleBold,
            chapterTurnToken: chapterTurnToken,
            pageJumpToken: tipPageJumpToken,
            pageJumpTarget: tipPageJumpTarget,
            chapterTurnDirection: chapterTurnDirection,
            onOpenLink: { url in openReviewLink(url) },
            showsReviewBubbles: showsReviewBubbles,
            reviewBubbleStyle: 0,
            reviewBubbleAccent: false,
            reviewBubbleImageRevision: bubbleStyles.revision,
            onLongPressText: { pick in quickReplacePick = pick },
            highlightRevision: highlightRules.revision,
            paragraphBlankLines: paragraphBlankLines,
            centerText: centerText,
            onSwipeUp: swipeUpExit ? { leaveReader() } : nil,
            onSwipeDown: pullDownBookmark ? { pullDownToBookmark() } : nil,
            speechHighlight: speechHighlightRange,
            speechHighlightColor: speechHighlightColor,
            titleStyleRevision: titleStyleRevision
        )
    }

    /// 朗读高亮：正在朗读的段落（按页朗读时不跟读定位，也不高亮）。
    private var speechHighlightRange: NSRange? {
        guard speechHighlightEnabled, isReadingThisBookAloud, speech.isSpeaking || speech.isPaused, !readAloudByPage else { return nil }
        let index = speech.currentSegmentIndex
        guard model.paragraphs.indices.contains(index) else { return nil }
        let paragraph = model.paragraphs[index]
        if let sentence = speechSentenceRange, sentence.location >= paragraph.id,
           NSMaxRange(sentence) <= paragraph.id + paragraph.text.utf16.count {
            return sentence
        }
        if speechUI.firstSegmentParagraph == index, let start = speechUI.firstSegmentStart,
           start > paragraph.id, start < paragraph.id + paragraph.text.utf16.count {
            return NSRange(location: start, length: paragraph.id + paragraph.text.utf16.count - start)
        }
        return NSRange(location: paragraph.id, length: paragraph.text.utf16.count)
    }

    private var speechHighlightColor: UIColor? {
        let hex = resolvedStyle.isDark ? speechHighlightDarkHex : speechHighlightLightHex
        return UIColor(readerHex: hex) ?? (resolvedStyle.isDark ? .systemOrange : .systemRed)
    }

    @ViewBuilder private var readerMenuDismissOverlay: some View {
        if showsReaderMenu {
            Color.black
                .opacity(resolvedStyle.isDark ? 0.08 : 0.03)
                .ignoresSafeArea()
                .contentShape(ReaderMenuDismissShape())
                .onTapGesture { showsReaderMenu = false }
                .accessibilityHidden(true)
        }
    }

    private var readingColumnMaxWidth: CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad ? 760 : .greatestFiniteMagnitude
    }

    private var adjacentReadiness: Int {
        (model.isPreviousWindowReady ? 1 : 0) | (model.isContinuationWindowReady ? 2 : 0)
    }

    /// 开书动画可以收尾了：正文有了，或本章已读完（出错 / 空章节 / 媒体页），EPUB 原版由排好第一页时另行通知。
    private var openReady: Bool {
        if usesOriginalEPUB { return false }
        if model.currentMediaURL != nil { return true }
        // 分页阅读的正文由正文视图自己报告（跳到阅读位置、稳定之后），这里不抢先报，否则动画层拿掉时还在跳页。
        if !model.content.isEmpty { return pageAnimation == 3 }
        return model.hasLoadedCurrentChapter && !model.isLoading
    }

    private var readerDisplayText: String {
        if !model.content.isEmpty { return model.content }
        if pageAnimation == 3 {
            return String(repeating: "\n", count: 80)
        }
        if model.isLoading || !model.hasLoadedCurrentChapter {
            // 正文加载中保持空白页，避免打开书时先闪一下提示文字再换成正文。
            return " "
        }
        let reason = model.diagnostics.first?.message ?? "当前书源没有返回正文。"
        return "本章加载失败\n\n\(reason)\n\n本章位置会保留，请继续向下进入下一章。"
    }

    private func continuousPosition(_ position: Int, content: String) -> Int {
        let length = content.isEmpty ? 80 : content.utf16.count
        return min(max(position, 0), max(length - 1, 0))
    }

    private var activeBackgroundImage: UIImage? {
        guard themeMode != "3" else { return nil }
        if useBackgroundImage { return backgroundImage }
        // 当前主题（预设、自定义、新建主题）自己的背景图。
        let style = resolvedStyle
        if style.id == ReaderStylePreset.customID, customUsesImage { return backgroundImage }
        if style.id == ReaderStylePreset.customDarkID, customDarkUsesImage { return darkBackgroundImage }
        _ = (presetOverridesData, userThemesData)
        return ReaderThemeLibrary.image(for: style.id, revision: backgroundRevision)
    }

    private var backgroundColor: Color {
        Color(uiColor: resolvedStyle.background)
    }

    private var foregroundColor: Color {
        Color(uiColor: resolvedStyle.foreground)
    }

    private var resolvedStyle: ReaderStylePreset {
        if themeMode == "3" { return .eInk }
        if let bound = ReaderStylePreset.boundToAppTheme(themeMode: themeMode) { return bound }
        _ = (customBackgroundHex, customForegroundHex, customDarkBackgroundHex, customDarkForegroundHex,
             presetOverridesData, userThemesData)
        if followSystemDark {
            // 「跟随系统深色模式」：系统深色用选中的深色主题，浅色时用浅色主题。
            if systemPrefersDark {
                return ReaderStylePreset.isDarkID(darkTheme) ? ReaderStylePreset.resolve(darkTheme) : ReaderStylePreset.resolve("night")
            }
            if ReaderStylePreset.isDarkID(theme) {
                return ReaderStylePreset.isDarkID(previousDayTheme) ? ReaderStylePreset.resolve("wechat") : preset(previousDayTheme)
            }
        }
        return preset(theme)
    }

    private func preset(_ id: String) -> ReaderStylePreset {
        id == ReaderStylePreset.customID ? ReaderStylePreset.custom() : ReaderStylePreset.resolve(id)
    }

    /// 系统（窗口场景）是否深色；「显示模式」强制深 / 浅时以它为准。
    private var systemPrefersDark: Bool {
        switch themeMode {
        case "2": return true
        case "1", "3": return false
        default:
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            return (scene?.traitCollection.userInterfaceStyle ?? .light) == .dark
        }
    }

    private var headerVisible: Bool {
        switch headerMode {
        case 1: true
        case 2: false
        default: hideStatusBar
        }
    }

    private var footerVisible: Bool { footerMode == 0 }

    private var pausesAutoReading: Bool {
        isWaitingForNextChapter
            || isWaitingForPreviousChapter
            || isWaitingForChapterTurn
            || showsReaderMenu
            || showsTableOfContents
            || showsBookmarks
            || illustrationChapter != nil || previewImage != nil
            || showsAutoReadControls
            || showsStyleControls
            || showsContentSearch
            || showsReplaceRules
            || showsReaderSettings
            || showsBookActions
            || showsClickActionSettings
            || showsContentEditor
    }


    @ViewBuilder
    private func readerTipBar(isHeader: Bool) -> some View {
        let _ = tipLayoutRevision
        let layout = ReaderTipLayoutStore.load()
        if layout.enabled || tipEditor.editing {
            readerTipComponentBar(isHeader: isHeader, layout: layout)
        } else {
            readerTipSlotBar(isHeader: isHeader)
        }
    }

    /// 组件布局的页眉 / 页脚（参考应用）：章节首页和正文页各一套，组件按位置摆放。
    private func readerTipComponentBar(isHeader: Bool, layout: ReaderTipLayout) -> some View {
        let firstPage = tipEditor.editing ? tipEditor.firstPage : (pageAnimation != 3 && currentPage == 1)
        let components = layout.components(firstPage: firstPage)
        let needsSeconds = components.contains { $0.kind == .timeSeconds }
        return TimelineView(.periodic(from: .now, by: needsSeconds ? 1 : 30)) { context in
            ReaderTipBandView(
                components: components,
                values: readerTipValues(date: context.date),
                color: foregroundColor,
                editing: tipEditor.editing,
                band: isHeader ? 0 : 1,
                measureFont: ReaderTipFont.uiFont(path: fontPath, enabled: tipCustomFont)
            )
            .font(ReaderTipFont.font(path: fontPath, enabled: tipCustomFont))
            .foregroundStyle(foregroundColor)
            .padding(.leading, isHeader ? headerPaddingLeft : footerPaddingLeft)
            .padding(.trailing, isHeader ? headerPaddingRight : footerPaddingRight)
            .overlay(alignment: .bottom) {
                if isHeader ? showHeaderLine : showFooterLine { Divider().overlay(foregroundColor.opacity(0.35)) }
            }
            .padding(.top, isHeader ? headerPaddingTop : footerPaddingTop)
            .padding(.bottom, isHeader ? headerPaddingBottom : footerPaddingBottom)
        }
        .allowsHitTesting(false)
    }

    /// 覆盖整个阅读区域的组件层：平时画自由摆放的组件；编辑时画全部组件、可拖到任意位置，中间是编辑工具条。
    @ViewBuilder
    private var readerTipCanvasLayer: some View {
        let _ = tipLayoutRevision
        let layout = ReaderTipLayoutStore.load()
        if tipEditor.editing || layout.enabled {
            let firstPage = tipEditor.editing ? tipEditor.firstPage : (pageAnimation != 3 && currentPage == 1)
            let components = layout.components(firstPage: firstPage)
            let needsSeconds = components.contains(where: { $0.kind == .timeSeconds })
            if tipEditor.editing || components.contains(where: { $0.y != nil }) {
                GeometryReader { proxy in
                    // 画布铺满整个屏幕（含状态栏和底部横条区域），组件能拖到最上和最下；
                    // 页眉页脚行的位置按全局坐标上报，这里换算到画布坐标。
                    let origin = proxy.frame(in: .global).origin
                    let bandFrames = tipEditor.bandFrames.mapValues { $0.offsetBy(dx: -origin.x, dy: -origin.y) }
                    ZStack {
                        TimelineView(.periodic(from: .now, by: needsSeconds ? 1 : 30)) { context in
                            ReaderTipCanvasView(
                                components: components,
                                values: readerTipValues(date: context.date),
                                color: foregroundColor,
                                size: proxy.size,
                                bandFrames: bandFrames,
                                editing: tipEditor.editing,
                                selectedID: tipEditor.selectedID,
                                onSelect: { tipEditor.selectedID = $0 },
                                onMove: { id, x, y, band in
                                    mutateTipLayout { items in
                                        if let index = items.firstIndex(where: { $0.id == id }) {
                                            items[index].x = x
                                            items[index].y = y
                                            items[index].band = band
                                        }
                                    }
                                },
                                onEdit: { tipEditor.editingComponent = $0 },
                                onDelete: { id in
                                    tipEditor.selectedID = nil
                                    mutateTipLayout { items in items.removeAll { $0.id == id } }
                                }
                            )
                            .font(ReaderTipFont.font(path: fontPath, enabled: tipCustomFont))
                            .foregroundStyle(foregroundColor)
                        }
                        // 工具条在组件层上面，按钮不会被画布的拖动手势挡住。
                        if tipEditor.editing { readerTipEditToolbar }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .ignoresSafeArea()
                .allowsHitTesting(tipEditor.editing)
                .transition(.opacity)
            }
        }
    }

    private func readerTipValues(date: Date) -> ReaderTipValues {
        let batteryValue = UIDevice.current.batteryLevel
        let chapterCount = max(model.readableChapterCount, 1)
        let readableIndex = model.readableNumber(at: model.currentIndex)
        return ReaderTipValues(
            bookName: book.name,
            chapterTitle: model.title,
            page: currentPage,
            totalPages: totalPages,
            chapterNumber: readableIndex,
            chapterCount: chapterCount,
            chapterFraction: chapterSliderFraction,
            totalFraction: chapterProgress,
            date: date,
            battery: batteryValue >= 0 ? Int((batteryValue * 100).rounded()) : 100,
            readingSeconds: max(Int(date.timeIntervalSince(tipEditor.openedAt)), 0)
        )
    }

    /// 编辑页眉页脚时浮在正文中间的工具条：「首页 / 正文」、添加组件、更多、退出编辑。
    private var readerTipEditToolbar: some View {
        ReaderTipEditToolbar(
            editsFirstPage: Binding(get: { tipEditor.firstPage },
                                    set: { value in
                                        tipEditor.firstPage = value
                                        tipEditor.selectedID = nil
                                        // 参考应用：点「首页」翻回本章第一页（有章节标题的那页），点「正文」翻到正文页，
                                        // 用当前的翻页动画，编辑的组件和看到的页面一致。
                                        guard pageAnimation != 3 else { return }
                                        if usesOriginalEPUB {
                                            epubBridge.reader?.showChapterPage(first: value)
                                            return
                                        }
                                        if value, currentPage != 1 {
                                            tipPageJumpTarget = 0
                                            tipPageJumpToken &+= 1
                                        } else if !value, currentPage == 1, totalPages > 1 {
                                            tipPageJumpTarget = 1
                                            tipPageJumpToken &+= 1
                                        }
                                    }),
            tint: readerChromeTint,
            background: backgroundColor,
            dark: resolvedStyle.isDark,
            onAdd: { tipEditor.showsAdd = true },
            onMore: {
                tipEditor.editing = false
                tipEditor.selectedID = nil
                quickStyleDestination = .headerFooter
            },
            onExit: {
                withAnimation(.easeOut(duration: 0.2)) {
                    tipEditor.editing = false
                    tipEditor.selectedID = nil
                }
            }
        )
    }

    private func mutateTipLayout(_ change: (inout [ReaderTipComponent]) -> Void) {
        var layout = ReaderTipLayoutStore.load()
        layout.enabled = true
        layout.update(firstPage: tipEditor.firstPage, change)
        ReaderTipLayoutStore.save(layout)
    }

    private func addTipComponent(_ kind: ReaderTipKind) {
        // 新组件先放在页面中间偏下（避开中间的编辑工具条），按住即可拖到任意位置。
        let component = ReaderTipComponent(kind: kind, band: 1, x: 0.5, y: 0.68,
                                           text: kind == .customDate ? "MM-dd HH:mm" : "")
        mutateTipLayout { $0.append(component) }
        tipEditor.selectedID = component.id
        if kind.isEditable {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { tipEditor.editingComponent = component }
        }
    }

    private func enterTipEditor() {
        showsReaderMenu = false
        if usesOriginalEPUB {
            // 原书排版：页眉页脚两行的位置来自引擎的页面几何（文字阅读页由页眉页脚栏自己上报）。
            tipEditor.bandFrames = epubBridge.reader?.tipBandFrames() ?? [:]
        }
        withAnimation(.easeOut(duration: 0.2)) {
            tipEditor.firstPage = pageAnimation != 3 && currentPage == 1
            tipEditor.selectedID = nil
            tipEditor.editing = true
        }
    }

    /// 原来的「页眉左 / 中 / 右」固定位置（设置里关掉组件布局时用）。
    private func readerTipSlotBar(isHeader: Bool) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            readerTipRow(
                isHeader ? [tipHeaderLeft, tipHeaderMiddle, tipHeaderRight] : [tipFooterLeft, tipFooterMiddle, tipFooterRight],
                date: context.date,
                showDivider: isHeader ? showHeaderLine : showFooterLine,
                isHeader: isHeader
            )
            .padding(.top, isHeader ? headerPaddingTop : footerPaddingTop)
            .padding(.bottom, isHeader ? headerPaddingBottom : footerPaddingBottom)
        }
        .allowsHitTesting(false)
    }

    private func readerTipRow(_ values: [Int], date: Date, showDivider: Bool, isHeader: Bool) -> some View {
        let texts = values.map { readerTipText($0, date: date) }
        return ReaderTipRowLayout(left: texts[0], middle: texts[1], right: texts[2])
        .font(ReaderTipFont.font(path: fontPath, enabled: tipCustomFont))
        .foregroundStyle(foregroundColor)
        .padding(.leading, isHeader ? headerPaddingLeft : footerPaddingLeft)
        .padding(.trailing, isHeader ? headerPaddingRight : footerPaddingRight)
        .overlay(alignment: .bottom) {
            if showDivider { Divider().overlay(foregroundColor.opacity(0.35)) }
        }
    }

    private func readerTipText(_ value: Int, date: Date) -> String {
        let time = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        let batteryValue = UIDevice.current.batteryLevel
        let battery = batteryValue >= 0 ? Int((batteryValue * 100).rounded()) : 100
        let chapterCount = max(model.readableChapterCount, 1)
        let readableIndex = model.readableNumber(at: model.currentIndex)
        let chapterFraction = chapterPageFraction
        let progress = min(max((Double(max(readableIndex - 1, 0)) + chapterFraction) / Double(chapterCount), 0), 1)
        let progressText = String(format: "%.1f%%", progress * 100)
        switch value {
        case 1: return model.title
        case 2: return time
        case 3: return "▰"
        case 4: return "\(currentPage)/\(totalPages)"
        case 5: return progressText
        case 6: return "\(currentPage)/\(totalPages)  \(progressText)"
        case 7: return book.name
        case 8: return "\(time) ▰"
        case 9: return "\(time) \(battery)%"
        case 10: return "\(battery)%"
        case 11: return "\(readableIndex)/\(chapterCount)"
        default: return ""
        }
    }

    private var readerChromeTint: Color {
        .primary
    }

    private var chapterProgress: Double {
        let chapter = max(model.readableChapterCount, 1)
        let readable = model.readableNumber(at: model.currentIndex)
        let pagePart = chapterPageFraction
        return min(max((Double(max(readable - 1, 0)) + pagePart) / Double(chapter), 0), 1)
    }

    /// 底部滑块显示的本章位置：翻页模式按页码，滚动模式按正文字符位置。
    private var chapterSliderFraction: Double {
        if pageAnimation == 3 {
            let length = model.content.utf16.count
            guard length > 1 else { return 0 }
            return min(max(Double(readerPosition) / Double(length - 1), 0), 1)
        }
        return chapterPageFraction
    }

    private var chapterPageFraction: Double {
        guard totalPages > 1 else { return 1 }
        return min(max(Double(max(currentPage - 1, 0)) / Double(totalPages - 1), 0), 1)
    }


    /// 左边缘右滑合上书：书不在书架上时和返回一样先问要不要加入书架（这一页弹回），否则可以直接合上。
    private func edgeSwipeCanClose() -> Bool {
        let automation = ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("-ui") }
        if !automation, !library.contains(book), book.origin != "local" {
            showsAddToShelfPrompt = true
            return false
        }
        return true
    }

    /// 合上书的动画已经由边缘手势做完：关掉阅读页时不再播放整页滑下去的动画。
    private func closeReaderWithoutAnimation() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { dismiss() }
    }

    /// 返回：书不在书架上（从发现、搜索直接进来读的）先问要不要加入书架。
    private func leaveReader() {
        let automation = ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("-ui") }
        if !automation, !library.contains(book), book.origin != "local" {
            showsAddToShelfPrompt = true
        } else if ReaderBookCloser.close() {
            // 和左边缘右滑一样合上书：封面盖上这一页，再缩回书架上的封面（仿 Yuedu-reader）。
        } else {
            dismiss()
        }
    }

    /// 顶部工具栏：悬浮的玻璃按钮（返回 / 书签 / 更多）+ 中间玻璃胶囊（书名、章节名）。
    /// 没有整条背景，只有各个控件本身能点；控件之间的空白由外层吞掉点击，不会穿透翻页。
    private var readerTopChrome: some View {
        HStack(spacing: 10) {
            readerGlassCircleButton("chevron.backward", label: "返回") { leaveReader() }
            VStack(spacing: 2) {
                Text(book.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(book.originName.isEmpty ? model.title : book.originName).lineLimit(1)
                    if model.loadedFromCache {
                        Image(systemName: "arrow.down.circle")
                            .accessibilityLabel("已缓存")
                    }
                }
                .font(.caption)
                .foregroundStyle(readerChromeTint.opacity(0.62))
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background { readerGlass(Capsule()) }
            .contentShape(Capsule())
            // 轻点书名胶囊打开书籍卡片，长按直接换源（参考 Yuedu）。
            .onTapGesture { toggleBookActionsCard() }
            .onLongPressGesture(minimumDuration: 0.45) {
                guard model.canEditContent else { return }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                showsBookActions = false
                openSourceSwitch()
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("轻点打开书籍卡片，长按换源")
            .accessibilityAction { toggleBookActionsCard() }
            .accessibilityAction(named: Text("换源")) {
                if model.canEditContent { openSourceSwitch() }
            }
            readerCoverButton
        }
        .foregroundStyle(readerChromeTint)
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        // 整条（含按钮之间的空白和状态栏区域）都吃掉点击，避免点空白处穿透到正文触发翻页。
        .background { Color.white.opacity(0.001).ignoresSafeArea(edges: .top).onTapGesture {} }
    }

    /// 玻璃材质：iOS 26 用系统 Liquid Glass，旧系统用毛玻璃 + 阅读底色轻染；
    /// 「减少透明度」或关闭玻璃模式时退回实色。
    @ViewBuilder
    private func readerGlass<S: InsettableShape>(_ shape: S) -> some View {
        if followsPanelTheme {
            // 外观主题「阅读半屏卡片跟随外观」：阅读页的菜单卡片也用主题卡片（界面效果 / 卡片背景）。
            ThemeSurface(shape: shape, isCard: true)
                .environment(\.colorScheme, resolvedStyle.isDark ? .dark : .light)
        } else {
            AppGlassSurface(shape: shape, tint: backgroundColor, tintOpacity: 0.32,
                            reduceTransparency: reduceTransparency)
                .environment(\.colorScheme, resolvedStyle.isDark ? .dark : .light)
        }
    }

    /// 大块面板（底栏、书籍操作、「大小」、朗读面板）的底：磨砂 + 阅读底色，不带 Liquid Glass 外圈的投影。
    /// 系统玻璃的投影即使按形状裁掉也会在浅色纸色上留下一圈灰影（书籍操作面板、底栏下沿都能看到）。
    @ViewBuilder
    private func readerPanelGlass<S: InsettableShape>(_ shape: S) -> some View {
        if followsPanelTheme {
            ThemeSurface(shape: shape, isCard: true)
                .environment(\.colorScheme, resolvedStyle.isDark ? .dark : .light)
        } else {
            ReaderPanelSurface(shape: shape, tint: backgroundColor, dark: resolvedStyle.isDark,
                               reduceTransparency: reduceTransparency)
        }
    }

    private var followsPanelTheme: Bool { appTheme.customization?.readerPanelFollowsTheme == true }

    private var readerIsDark: Bool { resolvedStyle.isDark }

    /// 外观主题「阅读工具栏图标 → 图标大小」（未自定义时沿用原来的大小）。
    private var readerToolbarIconPointSize: CGFloat {
        if let value = appTheme.customization?.readerToolbarIconSize { return CGFloat(min(max(value, 10), 40)) }
        return CGFloat(min(toolbarIconSize, 26))
    }

    /// 工具栏图标：外观主题里为亮色 / 深色选了图片就用图片，否则用系统图标。
    @ViewBuilder
    private func readerToolbarIcon(_ item: ThemeReaderToolbarItem?, symbol: String) -> some View {
        let size = readerToolbarIconPointSize
        if let item, let id = appTheme.customization?.readerToolbarIcon(item, dark: readerIsDark),
           let image = ThemeAssetStore.shared.image(for: id) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size + 4, height: size + 4)
        } else {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .regular))
        }
    }

    /// 底栏样式「聊天输入框」：进度卡片 + 一条像聊天输入框的胶囊（目录 · 搜索框 · 朗读 · 外观 · 更多）。
    private var readerChatBottomChrome: some View {
        VStack(spacing: 8) {
            readerChapterControls
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 2)
                .background { readerPanelGlass(RoundedRectangle(cornerRadius: 22, style: .continuous)) }
            HStack(spacing: 8) {
                readerChatButton(.toc, symbol: "list.bullet", label: "目录") {
                    showsReaderMenu = false
                    showsTableOfContents = true
                }
                Button {
                    showsReaderMenu = false
                    showsContentSearch = true
                } label: {
                    HStack(spacing: 8) {
                        readerToolbarIcon(.search, symbol: "magnifyingglass")
                            .foregroundStyle(readerChromeTint.opacity(0.7))
                        Text(book.origin == "local" ? "搜索全书" : "搜索本章内容")
                            .font(.subheadline)
                            .foregroundStyle(readerChromeTint.opacity(0.45))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background { readerGlass(Capsule()) }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索正文")
                if isReadingThisBookAloud {
                    readerChatButton(nil, symbol: "waveform", label: "朗读面板") { tapSpeechButton() }
                } else {
                    readerChatButton(.tts, symbol: "speaker.wave.2", label: "朗读") { tapSpeechButton() }
                }
                readerChatButton(.style, symbol: "textformat.size", label: "外观") {
                    showsReaderMenu = false
                    showsStyleControls = true
                }
                Menu {
                    Button {
                        showsReaderMenu = false
                        showsReaderSettings = true
                    } label: { Label("阅读设置", systemImage: "gearshape") }
                    if model.canEditContent {
                        Button(action: openSourceSwitch) { Label("换源", systemImage: "arrow.triangle.2.circlepath") }
                        if model.currentChapter != nil {
                            Divider()
                            Button {
                                showsReaderMenu = false
                                copyChapterURL()
                            } label: { Label("复制正文网址", systemImage: "link") }
                            Button {
                                showsReaderMenu = false
                                openContentDebug()
                            } label: { Label("调试正文", systemImage: "stethoscope") }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 46, height: 46)
                        .background { readerGlass(Circle()) }
                        .contentShape(Circle())
                }
                .accessibilityLabel("更多")
            }
        }
        .foregroundStyle(readerChromeTint)
        .frame(maxWidth: 560)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .background { Color.white.opacity(0.001).ignoresSafeArea(edges: .bottom).onTapGesture {} }
    }

    private func readerChatButton(_ item: ThemeReaderToolbarItem?, symbol: String, label: String,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            readerToolbarIcon(item, symbol: symbol)
                .frame(width: 46, height: 46)
                .background { readerGlass(Circle()) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func readerGlassCircleButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .background { readerGlass(Circle()) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// 右上角的圆形封面：轻点打开「书籍操作」面板（原「更多」菜单里的功能都在里面）。
    private var readerCoverButton: some View {
        Button {
            toggleBookActionsCard()
        } label: {
            BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.displayCoverUrl, width: 40, height: 56)
                .frame(width: 38, height: 38, alignment: .center)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(readerChromeTint.opacity(0.12), lineWidth: 0.5))
                .frame(width: 44, height: 44)
                .background { readerGlass(Circle()) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多")
        .accessibilityHint("书籍操作：搜索正文、书签列表、自动阅读等")
    }

    private func toggleBookActionsCard() {
        showsQuickStyle = false
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { showsBookActions.toggle() }
    }

    /// 关掉「书籍操作」面板后再打开另一个面板（两个 sheet 不能同时弹出）。
    private func afterBookActions(_ action: @escaping @MainActor () -> Void) {
        showsBookActions = false
        showsReaderMenu = false
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            action()
        }
    }

    private var isLocalEPUB: Bool {
        book.origin == "local" && URL(string: book.bookUrl)?.pathExtension.lowercased() == "epub"
    }

    /// 本地 EPUB：正文区换成自研 CoreText 引擎（原书排版：图片、注音、标题样式都保留）。
    private var usesOriginalEPUB: Bool { usesEPUBLayout && isLocalEPUB }

    /// 原书排版的间距：用户在设置里调过就用用户的；没调过（还是文字阅读的默认值）时用仿「阅读」的书籍排版默认值——
    /// 行距约 0.95 个字（行高约 2.35 倍字号）、段距约半个字、字距 0、左右边距约 1.5 个字（按参考视频逐帧量得）。
    private func epubSpacing(_ key: String, _ value: Double, default fallback: Double) -> Double {
        UserDefaults.standard.object(forKey: key) == nil ? fallback : value
    }

    private var epubPaneStyle: EPUBPaneStyle {
        let resolvedLineSpacing = epubSpacing("lineSpacingExtra", lineSpacing, default: (fontSize * 0.95).rounded())
        // 「段落间空行」：按整行高度加在段落之间（和文字阅读页一样不改文字，进度不受影响）。
        let blankLines = Double(max(paragraphBlankLines, 0)) * (fontSize * 1.25 + resolvedLineSpacing)
        return EPUBPaneStyle(
            fontSize: fontSize,
            fontName: ReaderTipFont.readerFont(path: fontPath, size: CGFloat(fontSize), weight: 0)?.fontName,
            boldText: fontWeight == 1,
            lightText: fontWeight == 2,
            lineSpacing: resolvedLineSpacing,
            paragraphSpacing: epubSpacing("paragraphSpacing", paragraphSpacing, default: (fontSize * 0.55).rounded()) + blankLines,
            letterSpacing: epubSpacing("letterSpacing", letterSpacing, default: 0),
            indentEm: Double(ParagraphIndentControl.characterCount(of: paragraphIndent)),
            textAlignment: centerText ? 2 : (fullJustify ? 1 : 0),
            publisherStyles: epubPublisherStyles,
            vertical: epubEffectiveVertical,
            paddingLeft: epubSpacing("paddingLeft", paddingLeft, default: (fontSize * 1.5).rounded()),
            paddingRight: epubSpacing("paddingRight", paddingRight, default: (fontSize * 1.5).rounded()),
            paddingTop: paddingTop,
            paddingBottom: paddingBottom,
            pageAnimation: pageAnimation,
            showsHeader: headerVisible,
            showsFooter: footerVisible,
            backgroundColor: resolvedStyle.background,
            textColor: resolvedStyle.foreground,
            backgroundImage: activeBackgroundImage,
            // 编辑页眉页脚时组件由编辑层画（可以拖动），页面上先不画，免得出现两份。
            tips: tipEditor.editing ? EPUBTipConfiguration(font: epubTipConfiguration.font) : epubTipConfiguration,
            headerPadding: UIEdgeInsets(top: headerPaddingTop, left: headerPaddingLeft, bottom: headerPaddingBottom, right: headerPaddingRight),
            footerPadding: UIEdgeInsets(top: footerPaddingTop, left: footerPaddingLeft, bottom: footerPaddingBottom, right: footerPaddingRight),
            underlineMode: underlineMode,
            textTransform: EPUBTextTransformCache.transformer(book: book, rules: model.usesReplaceRules ? replaceRules.rules : [],
                                                              converter: chineseConverterType, editRevision: epubEditRevision),
            highlightKey: "\(highlightRules.revision)|\(highlightRules.enabled)|\(resolvedStyle.isDark)|\(resolvedStyle.foreground.description)",
            swipeUpExit: swipeUpExit,
            headingStyle: epubHeadingStyle,
            fontTransform: EPUBHighlightFontTransform.make(),
            rightToLeft: epubEffectiveRightToLeft
        )
    }

    /// 竖排：这本书有自己的记录（书里声明过方向）时按记录，否则按全局开关。
    private var epubEffectiveVertical: Bool { epubBookDirection?.vertical ?? epubVerticalText }
    private var epubEffectiveRightToLeft: Bool { epubBookDirection?.rightToLeft ?? epubRightToLeft }

    /// 设置里的「竖排」开关：这本书声明过竖排（有自己的记录）时改这本书的记录（以后都按用户的），否则改全局开关。
    private var epubVerticalBinding: Binding<Bool> {
        Binding(
            get: { epubEffectiveVertical },
            set: { value in
                if var record = epubBookDirection, record.vertical != nil {
                    record.vertical = value
                    epubBookDirection = record
                    EPUBBookDirection.save(record, bookUrl: book.bookUrl)
                } else {
                    epubVerticalText = value
                }
            }
        )
    }

    private var epubRightToLeftBinding: Binding<Bool> {
        Binding(
            get: { epubEffectiveRightToLeft },
            set: { value in
                if var record = epubBookDirection, record.rightToLeft != nil {
                    record.rightToLeft = value
                    epubBookDirection = record
                    EPUBBookDirection.save(record, bookUrl: book.bookUrl)
                } else {
                    epubRightToLeft = value
                }
            }
        )
    }

    /// 第一次打开本地 EPUB：读书里声明的排版方向（竖排 / 从右往左），记成这本书的初始设置。
    private func loadEPUBBookDirection() {
        guard isLocalEPUB else { return }
        let bookUrl = book.bookUrl
        if let record = EPUBBookDirection.record(bookUrl: bookUrl) {
            epubBookDirection = record
            return
        }
        guard let url = URL(string: bookUrl), url.isFileURL else { return }
        Task { @MainActor in
            let declared = await Task.detached(priority: .userInitiated) { () -> EPUBDeclaredDirection? in
                guard let publication = try? EPUBPublication(url: url) else { return nil }
                return publication.declaredDirection()
            }.value
            // 读的过程中已经记下了（同一本书别处打开过）：不覆盖。
            if let existing = EPUBBookDirection.record(bookUrl: bookUrl) {
                epubBookDirection = existing
                return
            }
            let record = EPUBBookDirection.initialRecord(declared)
            EPUBBookDirection.save(record, bookUrl: bookUrl)
            epubBookDirection = record
        }
    }

    /// 「章节标题样式」换算成 EPUB 标题样式（简单样式的位置、字号增量、加粗、颜色、上下间距）；没打开时按原书。
    private var epubHeadingStyle: EPUBHeadingStyle? {
        guard epubTitleStyle else { return nil }
        var rgba: [Double]?
        if !titleColorHex.isEmpty, let color = UIColor(readerHex: titleColorHex) {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if color.getRed(&r, green: &g, blue: &b, alpha: &a) { rgba = [Double(r), Double(g), Double(b), Double(a)] }
        }
        return EPUBHeadingStyle(alignment: titleMode == 1 ? 1 : 0, sizeDelta: titleSize, bold: titleBold, color: rgba,
                                topSpacing: titleTopSpacing, bottomSpacing: titleBottomSpacing)
    }

    /// EPUB 页眉页脚：和文字阅读页同一套组件设置（组件布局，或关掉组件布局时的「页眉左 / 中 / 右」经典位置）。
    private var epubTipConfiguration: EPUBTipConfiguration {
        _ = (tipLayoutRevision, tipHeaderLeft, tipHeaderMiddle, tipHeaderRight, tipFooterLeft, tipFooterMiddle, tipFooterRight)
        let layout = ReaderTipLayoutStore.load()
        let first = layout.enabled ? layout.firstPage : ReaderTipLayoutStore.migratedFromSlots()
        let body = layout.enabled ? layout.body : first
        return EPUBTipConfiguration(firstPage: first, body: body, headerLine: showHeaderLine, footerLine: showFooterLine,
                                    font: ReaderTipFont.uiFont(path: fontPath, enabled: tipCustomFont))
    }

    private var epubOriginalPane: some View {
        EPUBOriginalPane(
            book: book,
            chapters: model.chapters,
            initialIndex: model.currentIndex,
            requestedIndex: model.currentIndex,
            style: epubPaneStyle,
            bridge: epubBridge,
            isMenuShown: { showsReaderMenu },
            onMenu: { visible in
                withAnimation(pageAnimation == 4 ? nil : .easeOut(duration: 0.22)) { showsReaderMenu = visible }
            },
            onChapter: { index in
                guard index != model.currentIndex, model.chapters.indices.contains(index) else { return }
                model.select(index: index)
            },
            onImage: { url in previewImage = ReaderPreviewImage(url: url) },
            onSave: { [weak library] chapter, json in
                if speechFollowSuspended, isReadingThisBookAloud { return }
                let current = book
                Task { await library?.updateProgress(for: current, chapter: chapter, epubLocation: json) }
            },
            clickActions: { clickActions },
            onAction: { action in handleTapAction(action) },
            onPage: { page, total, progression in
                ReaderOpenSignal.ready = true
                // 重新打开正在（后台）朗读的书：排版好第一页后接上跟读和高亮（暂停中也显示读到哪一段）。
                if !epubSpeechAttached, isReadingThisBookAloud, let reader = epubBridge.reader {
                    epubSpeechAttached = true
                    followEPUBSpeech(segment: speech.currentSegmentIndex)
                    wireEPUBSpeechFollow(reader)
                }
                // 页眉页脚的页码、进度，以及朗读从哪里开始，都跟着原书排版的当前页走。
                if currentPage != page { currentPage = page }
                if totalPages != total { totalPages = total }
                let length = model.content.utf16.count
                let position = length > 0 ? min(Int(Double(length) * progression), max(length - 1, 0)) : 0
                if readerPosition != position { readerPosition = position }
            },
            onSwipeUp: swipeUpExit ? { leaveReader() } : nil,
            decorations: { [foreground = resolvedStyle.foreground] text in
                EPUBHighlightSpans.make(text: text, foreground: foreground)
            },
            onLongPressText: { word, paragraph in
                // 长按快速替换：和文字阅读页同一个面板，保存后规则立即作用在 EPUB 上（引擎按新规则重新排版、位置不变）。
                quickReplacePick = ReaderTextPick(word: word, paragraph: paragraph)
            },
            onNotice: { message in showReaderNotice(message) }
        )
    }

    /// 书籍操作卡片（轻点右上角封面，从顶栏下方展开，和参考应用一致）：上面是封面、书名、作者、来源、进度；
    /// 下面是操作网格：刷新、刷新目录、清缓存并刷新、换源、替换净化、书签列表、浏览器打开，以及本书的其它操作。
    private var bookActionsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.displayCoverUrl, width: 52, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(book.name)
                        .font(.headline)
                        .lineLimit(1)
                    if !book.author.isEmpty {
                        Text(book.author)
                            .font(.caption)
                            .foregroundStyle(readerChromeTint.opacity(0.6))
                            .lineLimit(1)
                    }
                    if !book.originName.isEmpty {
                        readerInfoTag("来源", book.originName)
                    }
                    readerInfoTag("进度", "\(model.readableNumber(at: model.currentIndex)) / \(model.readableChapterCount)")
                }
                Spacer(minLength: 0)
                if canOpenBookDetail {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(readerChromeTint.opacity(0.35))
                        .padding(.top, 28)
                        .accessibilityHidden(true)
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(readerChromeTint.opacity(0.05)))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            // 点书本信息进书籍详情（在线书进书籍详情页，本地书进本地书详情）。
            .onTapGesture {
                guard canOpenBookDetail else { return }
                // 先把当前进度写进书架，详情页读到的是最新进度。
                saveProgress(immediate: true)
                afterBookActions { sourceSheet = .detail }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(canOpenBookDetail ? .isButton : [])
            .accessibilityHint(canOpenBookDetail ? "打开书籍详情" : "")
            ReaderBookActionGrid(items: bookActionItems, columns: 4) { item in
                bookAction(item.icon, item.title, enabled: item.enabled, action: item.action)
            }
        }
        .foregroundStyle(readerChromeTint)
        .padding(14)
        // 卡片高度只按内容（参考应用）：不随可用空间拉伸。
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 560)
        .background { readerPanelGlass(RoundedRectangle(cornerRadius: 24, style: .continuous)) }
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onTapGesture {}
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityIdentifier("reader.bookActions")
    }

    private func readerInfoTag(_ label: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(ReadingTheme.accent.opacity(0.15)))
                .foregroundStyle(ReadingTheme.accent)
            Text(value)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
    }

    /// 本章在书源网站上的地址（网络书籍才有）。
    private var chapterWebURL: URL? {
        guard model.canEditContent, let raw = model.currentChapter?.url else { return nil }
        return ReaderChapterLink.webURL(chapterURL: raw, bookURL: book.bookUrl)
    }

    /// 这本书现在用的书源（书源管理里改过就用改过的）。
    private var currentSource: BookSource? {
        guard let source = model.source else { return nil }
        return sourceLibrary.sources.first { $0.id == source.id } ?? source
    }

    /// 书源配置了登录地址：书籍卡片和加载失败页显示「登录」。
    private var sourceLoginTarget: BookSource? {
        guard let source = currentSource,
              !(source.loginUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return source
    }

    /// 书籍卡片头能不能点进详情：本地书，或者有书源的在线书（示范书、丢了书源的在线书不行）。
    private var canOpenBookDetail: Bool {
        book.origin == "local" || currentSource != nil
    }

    /// 复制本章正文网址（没有网页地址时复制原始章节地址）。
    private func copyChapterURL() {
        guard let chapter = model.currentChapter else { return }
        UIPasteboard.general.string = chapterWebURL?.absoluteString ?? chapter.url
        showReaderNotice("已复制正文网址")
    }

    /// 调试正文：用本章地址直接走书源的正文规则。
    private func openContentDebug() {
        guard let source = currentSource, let chapter = model.currentChapter else { return }
        sourceSheet = .debug(SourceDebugContentTarget(book: model.book, chapter: chapter,
                                                      nextChapterURL: model.nextChapter?.url), source)
    }

    /// 阅读页里改书籍变量：本次阅读立即生效，书在书架上时一起保存。
    private func saveBookVariable(_ value: String) {
        let variable = BookVariableCoding.setting(value, in: model.book.variable)
        model.updateBookVariable(variable)
        if var stored = library.books.first(where: { $0.bookUrl == model.book.bookUrl }) {
            stored.variable = variable
            let updated = stored
            Task { await library.addOrUpdate(updated) }
        }
        showReaderNotice(value.isEmpty ? "已清除书籍变量" : "书籍变量已保存")
    }

    @ViewBuilder
    private func sourceSheetView(_ sheet: ReaderSourceSheet) -> some View {
        switch sheet {
        case .login(let source):
            ReadingNavigationStack {
                SourceLoginView(source: source)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { sourceSheet = nil } }
                    }
            }
        case .sourceVariable(let source):
            SourceVariableEditorSheet(sourceURL: source.bookSourceUrl, comment: source.variableComment) { value in
                showReaderNotice(value.isEmpty ? "已清除源变量" : "源变量已保存")
            }
        case .bookVariable:
            BookVariableEditorSheet(
                title: "书籍变量",
                caption: "书籍变量 (bookVariable)",
                hint: "可在 JS 中通过 book.getVariable(\"custom\") 获取",
                clearTitle: "清除书籍变量",
                comment: currentSource?.variableComment,
                initial: BookVariableCoding.customValue(model.book.variable)
            ) { value in saveBookVariable(value) }
        case .detail:
            ReadingNavigationStack {
                Group {
                    if book.origin != "local", let source = currentSource {
                        BookDetailView(
                            book: library.books.first { $0.bookUrl == book.bookUrl } ?? model.book,
                            source: source,
                            readerActions: BookDetailReaderActions(
                                close: { sourceSheet = nil },
                                openChapter: { index in
                                    sourceSheet = nil
                                    jumpToChapter(index)
                                }
                            )
                        )
                    } else {
                        LocalBookDetailView(book: library.books.first { $0.bookUrl == book.bookUrl } ?? model.book)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { sourceSheet = nil } }
                }
            }
            .environmentObject(library)
            .environmentObject(sourceLibrary)
            .environmentObject(replaceRules)
            .environmentObject(activity)
        case .debug(let target, let source):
            ReadingNavigationStack {
                SourceDebugView(source: source, contentTarget: target)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { sourceSheet = nil } }
                    }
            }
        case .web(let url, let source):
            ReadingNavigationStack {
                SourceWebPageView(url: url, source: source)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { sourceSheet = nil } }
                    }
            }
        }
    }

    /// 换源生效：等进度存完，书架换成新书源的这本书，阅读页换上新目录并按章节名回到原来读的那一章。
    private func commitSourceSwitch(_ report: BookSourceSwitchReport, source: BookSource) async {
        await progressSaveTask?.value
        await activity.endReading(book)
        await library.replace(oldBookURL: book.bookUrl, with: report.book)
        model.applySourceSwitch(report, source: source)
        readerPosition = report.book.durChapterPos
        readerJumpPosition = nil
        readerPageRanges = []
        readerRenderRevision &+= 1
        activity.beginReading(report.book)
    }

    enum AutoSourceTrigger { case sourceUnavailable, tocFailed, deletedCurrent }

    /// 打开书时：书架上的这本书用的书源已被删除或停用，且打开了「自动换源」，就自动换一个能读的同名书源。
    private func autoChangeSourceIfUnavailable() async {
        guard !checkedSourceOnOpen, autoChangeSourceEnabled, let source = model.source, model.canEditContent,
              !ProcessInfo.processInfo.arguments.contains("-uiDemo") else { return }
        checkedSourceOnOpen = true
        if !sourceLibrary.hasLoaded { await sourceLibrary.load() }
        guard sourceLibrary.hasLoaded, !sourceLibrary.sources.isEmpty,
              model.source?.id == source.id,
              library.books.contains(where: { $0.bookUrl == model.book.bookUrl }) else { return }
        let stored = sourceLibrary.sources.first { $0.id == source.id }
        guard ReaderAutoSourcePolicy.isUnavailable(stored),
              !ReaderAutoSourcePolicy.recentlyFailed(bookURL: model.book.bookUrl) else { return }
        autoChangeSource(.sourceUnavailable)
    }

    /// 自动换源：按书名（打开「校验作者」时加作者）找第一个能读出目录和本章正文的书源，按章节名保持阅读位置。
    /// 删掉当前书源时总是换（不然这本书就读不了了）；其余情况看「自动换源」开关。
    private func autoChangeSource(_ trigger: AutoSourceTrigger) {
        guard !isAutoChangingSource, let source = model.source else { return }
        guard trigger == .deletedCurrent || autoChangeSourceEnabled else { return }
        isAutoChangingSource = true
        stopSpeechIfNeeded()
        isAutoReading = false
        saveProgress(immediate: true)
        let current = model.bookForSourceSwitch(position: readerPosition)
        let sources = sourceLibrary.sources
        let checkAuthor = SourceSwitchOptions.load().checkAuthor
        LegadoCrashLog.mark("自动换源 \(trigger) 《\(current.name)》 原书源 \(source.bookSourceName)")
        autoSourceNoticeTask?.cancel()
        autoSourceNotice = "正在自动换源…"
        Task {
            let service = BookSourceSwitchService(chapterRepository: AppBookChapterRepository.live())
            let found = await service.firstAvailableSource(
                for: current, sources: sources, checkAuthor: checkAuthor, excludingSourceIDs: [source.id]
            )
            // 换源期间用户自己换了书源：不再覆盖。
            if let found, model.source?.id == source.id {
                await commitSourceSwitch(found.report, source: found.source)
                finishAutoSourceNotice("已换到「\(found.source.bookSourceName)」")
            } else if found == nil {
                ReaderAutoSourcePolicy.recordFailure(bookURL: current.bookUrl)
                finishAutoSourceNotice(checkAuthor ? "自动换源失败：没有找到书名和作者一致、能读的书源"
                                                   : "自动换源失败：没有找到能读的同名书源")
            } else {
                finishAutoSourceNotice(nil)
            }
            isAutoChangingSource = false
        }
    }

    private func finishAutoSourceNotice(_ text: String?) {
        autoSourceNoticeTask?.cancel()
        autoSourceNotice = text
        guard text != nil else { return }
        autoSourceNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            autoSourceNotice = nil
        }
    }

    private func openSourceLogin(_ source: BookSource) {
        retriesAfterLogin = true
        loginStampBeforeLogin = CachedChapterContent.loginStamp(for: source)
        sourceSheet = .login(source)
    }

    /// 在阅读页里登录书源后：本章之前没读出来，或者登录信息变了（登录成功），就重新获取本章。
    private func retryChapterAfterLoginIfNeeded() {
        guard retriesAfterLogin else { return }
        retriesAfterLogin = false
        guard model.canEditContent, !model.isLoading, let source = currentSource else { return }
        let failed = model.currentChapterError != nil || model.content.isEmpty
        guard ReaderAutoSourcePolicy.shouldRetryAfterLogin(
            chapterFailed: failed,
            stampBefore: loginStampBeforeLogin,
            stampAfter: CachedChapterContent.loginStamp(for: source)
        ) else { return }
        retryCurrentChapterForMode()
        showReaderNotice("正在重新获取本章…")
    }

    private func showReaderNotice(_ text: String) {
        readerNoticeTask?.cancel()
        readerNotice = text
        readerNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            readerNotice = nil
        }
    }

    /// 刷新目录：重新向书源取目录，换上新目录后当前章按地址找回，书架同步更新。
    private func refreshTableOfContents(retryFailedChapter: Bool = false) {
        guard let source = model.source, !isRefreshingToc else { return }
        isRefreshingToc = true
        showReaderNotice(retryFailedChapter ? "多章正文加载失败，正在重新获取目录…" : "正在刷新目录…")
        let stored = model.book
        let all = sourceLibrary.sources
        Task {
            // 刷新目录只在当前书源上取；读不出来时由阅读页决定要不要自动换源（详情模型不再悄悄换源）。
            let detail = BookDetailViewModel(book: stored, source: source, allowsAutoSourceFallback: false)
            await detail.refresh(sources: all)
            isRefreshingToc = false
            guard detail.state == .ready, !detail.chapters.isEmpty else {
                if retryFailedChapter, autoChangeSourceEnabled, model.source?.id == source.id {
                    autoChangeSource(.tocFailed)
                } else {
                    showReaderNotice("目录刷新失败，稍后再试")
                }
                return
            }
            let latest = library.books.first { $0.bookUrl == stored.bookUrl } ?? stored
            detail.restoreUserSettings(from: latest)
            detail.restoreReadingProgress(from: latest)
            model.replaceChapters(detail.chapters)
            if library.books.contains(where: { $0.bookUrl == stored.bookUrl }) {
                var updated = detail.book
                updated.type = latest.type
                updated.variable = latest.variable
                await library.addOrUpdate(updated)
            }
            showReaderNotice("目录已刷新，共 \(detail.chapters.filter { !$0.isVolume }.count) 章")
            // 自动重取目录后：本章还是失败的就按新目录重新获取。
            if retryFailedChapter, model.currentChapterError != nil || model.content.isEmpty {
                await model.load(rules: model.usesReplaceRules ? replaceRules.rules : [], forceRefresh: true,
                                 prefetchNextChapter: pageAnimation != 3)
            }
        }
    }

    /// 清缓存并刷新：清掉这本书缓存的正文，重新从书源获取本章。
    private func clearCacheAndRefresh() {
        stopSpeechIfNeeded()
        Task {
            await model.clearCacheAndReload(rules: replaceRules.rules, prefetchNextChapter: pageAnimation != 3)
            readerPosition = min(readerPosition, model.content.utf16.count)
            showReaderNotice("已清除缓存并重新获取")
        }
    }

    /// 书籍操作网格里的项（先算出列表再按行排：LazyVGrid 的格子会各自做出现动画，和卡片本身的动画错开，出现「图标先浮出来」的残影）。
    private var bookActionItems: [ReaderBookActionItem] {
        var items: [ReaderBookActionItem] = []
        // 原书排版（本地 EPUB）和本地 TXT：刷新、刷新目录、清缓存、换源、浏览器打开、编辑正文都只对书源书籍有意义，不显示
        // （以前本地 TXT 显示一排灰掉的按钮）。
        let networkOnly = !usesOriginalEPUB && book.origin != "local"
        if networkOnly {
            items.append(ReaderBookActionItem("arrow.clockwise", "刷新", enabled: !model.isLoading && model.canEditContent, action: {
                showsBookActions = false
                refreshCurrentChapter()
            }))
            items.append(ReaderBookActionItem("list.bullet.rectangle", "刷新目录", enabled: model.canEditContent && !isRefreshingToc, action: {
                showsBookActions = false
                refreshTableOfContents()
            }))
            items.append(ReaderBookActionItem("trash.circle", "清缓存并刷新", enabled: !model.isLoading && model.canEditContent, action: {
                showsBookActions = false
                clearCacheAndRefresh()
            }))
            items.append(ReaderBookActionItem("arrow.triangle.2.circlepath", "换源", enabled: model.canEditContent, action: {
                afterBookActions { openSourceSwitch() }
            }))
            items.append(ReaderBookActionItem("arrow.down.circle", "缓存",
                                              enabled: model.canEditContent && !model.chapters.isEmpty, action: {
                afterBookActions { showsCacheSheet = true }
            }))
        }
        // 替换净化：原书排版也生效（引擎逐个文字节点套用作用于正文的规则）。
        items.append(ReaderBookActionItem("wand.and.stars", "替换净化", action: {
            afterBookActions { showsReplaceRules = true }
        }))
        items.append(ReaderBookActionItem("bookmark", "书签列表", action: {
            afterBookActions { showsBookmarks = true }
        }))
        if networkOnly {
            // 应用内打开本章网页，带上书源请求头和 Cookie（需要登录的站点也是登录状态）。
            items.append(ReaderBookActionItem("safari", "浏览器打开", enabled: chapterWebURL != nil && currentSource != nil, action: {
                guard let url = chapterWebURL, let source = currentSource else { return }
                afterBookActions { sourceSheet = .web(url, source) }
            }))
            if let source = sourceLoginTarget {
                items.append(ReaderBookActionItem("person.badge.key", "登录", action: {
                    afterBookActions { openSourceLogin(source) }
                }))
            }
        }
        items.append(ReaderBookActionItem(bookmarkSaved ? "bookmark.fill" : "bookmark.circle", bookmarkSaved ? "取消书签" : "添加书签",
                   enabled: !isSavingBookmark, action: {
            toggleBookmark()
        }))
        if networkOnly {
            items.append(ReaderBookActionItem("square.and.pencil", "编辑正文", enabled: model.canEditContent && !model.content.isEmpty, action: {
                afterBookActions {
                    editedContent = model.content
                    contentEditError = nil
                    showsContentEditor = true
                }
            }))
        } else if usesOriginalEPUB {
            // 原书排版：编辑的是引擎显示的这一章文字，改动作为覆盖层保存（不改书的文件，可以恢复原文）。
            items.append(ReaderBookActionItem("square.and.pencil", "编辑正文", action: {
                afterBookActions { openEPUBContentEditor() }
            }))
        }
        items.append(ReaderBookActionItem(isAutoReading ? "stop.circle" : "play.circle", isAutoReading ? "停止自动阅读" : "自动阅读", action: {
            if isAutoReading {
                isAutoReading = false
                showsBookActions = false
            } else {
                afterBookActions { showsAutoReadControls = true }
            }
        }))
        items.append(ReaderBookActionItem(resolvedStyle.isDark ? "sun.max" : "moon",
                   resolvedStyle.isDark ? "切换为日间" : "切换为夜间",
                   enabled: themeMode != "3", action: {
            toggleNightTheme()
        }))
        if isLocalEPUB {
            items.append(ReaderBookActionItem("photo.on.rectangle", "本章插图", action: {
                afterBookActions { illustrationChapter = model.currentChapter }
            }))
        }
        // 书源自带的评论 / 功能入口（番茄等书源的 callBackJs 与评论函数），和安卓「阅读」一致。
        if model.hasSourceCallback {
            items.append(ReaderBookActionItem("text.bubble", "书评", action: {
                afterBookActions { openSourceScript(sourceEventScript("clickBookName")) }
            }))
            items.append(ReaderBookActionItem("square.grid.2x2", "作品功能", action: {
                afterBookActions { openSourceScript(sourceEventScript("clickCustomButton")) }
            }))
        }
        if model.sourceDefines("getChapComments") {
            items.append(ReaderBookActionItem("bubble.left.and.bubble.right", "本章章评", action: {
                afterBookActions { openSourceScript(chapterCommentScript("getChapComments")) }
            }))
        }
        if model.sourceDefines("getAuthorSay") {
            items.append(ReaderBookActionItem("pencil.and.outline", "作家说", action: {
                afterBookActions { openSourceScript(chapterCommentScript("getAuthorSay")) }
            }))
        }
        if networkOnly {
            items.append(ReaderBookActionItem("curlybraces", "源变量", enabled: currentSource != nil, action: {
                guard let source = currentSource else { return }
                afterBookActions { sourceSheet = .sourceVariable(source) }
            }))
            items.append(ReaderBookActionItem("square.text.square", "书籍变量", action: {
                afterBookActions { sourceSheet = .bookVariable }
            }))
            items.append(ReaderBookActionItem("link", "复制网址", enabled: model.currentChapter != nil && model.canEditContent, action: {
                showsBookActions = false
                copyChapterURL()
            }))
            items.append(ReaderBookActionItem("stethoscope", "调试正文", enabled: model.currentChapter != nil && currentSource != nil, action: {
                afterBookActions { openContentDebug() }
            }))
        }
        return items
    }

    private func bookAction(_ icon: String, _ title: String, enabled: Bool = true,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(enabled ? ReadingTheme.accent : Color.secondary.opacity(0.5))
                    .frame(height: 26)
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Color.primary : Color.secondary.opacity(0.5))
        .disabled(!enabled)
        .accessibilityLabel(title)
    }

    /// 底栏（参考应用 1:1）：第一行章节名和页码，第二行「‹ 进度 ›」，第三行目录 · 朗读 · 搜索 · 大小。
    /// 换源在右上角封面的书籍操作里，其它阅读设置在「大小」面板的入口里。
    private var readerBottomChrome: some View {
        VStack(spacing: 4) {
            readerChapterControls
            HStack(spacing: 0) {
                readerBarIcon(.toc, symbol: "list.bullet", label: "目录") {
                    showsReaderMenu = false
                    showsTableOfContents = true
                }
                .accessibilityIdentifier("reader.toolbar.toc")
                // 仿 Yuedu-reader：轻点「朗读」从本页开头读、菜单收起、浮出朗读胶囊（图标变成声波）；朗读中再点打开朗读面板。
                readerBarIcon(isReadingThisBookAloud ? nil : .tts,
                              symbol: isReadingThisBookAloud ? "waveform" : "speaker.wave.2",
                              label: isReadingThisBookAloud ? "朗读面板" : "朗读",
                              isActive: isReadingThisBookAloud) { tapSpeechButton() }
                .accessibilityIdentifier("reader.toolbar.speech")
                readerBarIcon(.search, symbol: "magnifyingglass", label: "搜索") {
                    showsReaderMenu = false
                    showsContentSearch = true
                }
                .accessibilityIdentifier("reader.toolbar.search")
                Button {
                    showsBookActions = false
                    // 朗读面板改由「朗读」按钮和朗读胶囊打开，「大小」始终打开字号 / 主题面板。
                    withAnimation(.easeOut(duration: 0.2)) { showsQuickStyle = true }
                } label: {
                    Group {
                        if appTheme.customization?.readerToolbarIcon(.style, dark: readerIsDark) != nil {
                            readerToolbarIcon(.style, symbol: "textformat.size")
                        } else {
                            Text("大小")
                                .font(.system(size: max(15, readerToolbarIconPointSize - 4), weight: .semibold))
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("大小")
                .accessibilityHint("字号、主题、翻页方式和阅读设置")
                .accessibilityIdentifier("reader.toolbar.style")
            }
        }
        .foregroundStyle(readerChromeTint)
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 4)
        .frame(maxWidth: 560)
        .background { readerPanelGlass(RoundedRectangle(cornerRadius: 26, style: .continuous)) }
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .onTapGesture {}
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        // 卡片四周和底部安全区的空白也吃掉点击，不穿透到正文。
        .background { Color.white.opacity(0.001).ignoresSafeArea(edges: .bottom).onTapGesture {} }
    }

    private func readerBarIcon(_ item: ThemeReaderToolbarItem?, symbol: String, label: String,
                               isActive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            readerToolbarIcon(item, symbol: symbol)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background {
                    if isActive {
                        Capsule().fill(readerChromeTint.opacity(0.1)).padding(.horizontal, 14).padding(.vertical, 4)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// 「大小」面板：替换底栏显示，轻点正文空白处收起。
    private var readerQuickStyleChrome: some View {
        ReaderQuickStylePanel(pageAnimation: $pageAnimation, tint: readerChromeTint, isEPUB: usesOriginalEPUB) { action in
            handleQuickStyleAction(action)
        }
        .padding(14)
        .frame(maxWidth: 560)
        .background { readerPanelGlass(RoundedRectangle(cornerRadius: 26, style: .continuous)) }
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .onTapGesture {}
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .background { Color.white.opacity(0.001).ignoresSafeArea(edges: .bottom).onTapGesture {} }
        .accessibilityIdentifier("reader.quickStyle")
    }

    /// 朗读面板和胶囊的外观：和阅读页其他面板同一种玻璃 / 主题卡片。
    private var speechChrome: ReaderSpeechChrome {
        ReaderSpeechChrome(tint: backgroundColor, dark: resolvedStyle.isDark,
                           reduceTransparency: reduceTransparency, followsTheme: followsPanelTheme)
    }

    /// 这本书正在朗读（别的书在后台朗读时不显示它的胶囊）。
    private var isReadingThisBookAloud: Bool {
        speech.isActive && (readAloud.book == nil || readAloud.book?.bookUrl == book.bookUrl)
    }

    private var speechChapterTitle: String {
        readAloud.book?.bookUrl == book.bookUrl && !readAloud.chapterTitle.isEmpty ? readAloud.chapterTitle : model.title
    }

    /// 朗读胶囊 + 朗读面板（盖在正文和菜单上面）：胶囊在朗读时一直在；面板从底部浮起，点外面或往下拖收起。
    @ViewBuilder private var readerSpeechOverlay: some View {
        ZStack(alignment: .bottom) {
            speechFollowPrompt
            if isReadingThisBookAloud && !speechUI.showsPanel && !audioPlayerInline {
                ReaderSpeechCapsule(
                    speech: speech,
                    bookName: book.name,
                    author: book.author,
                    coverURL: book.displayCoverUrl,
                    artwork: readAloud.artwork,
                    barsVisible: showsReaderMenu,
                    chrome: speechChrome,
                    onOpenPanel: { openSpeechPanel() },
                    onStop: { stopSpeechFromPanel() }
                )
                .transition(.opacity)
            }
            if speechUI.showsPanel {
                Color.black
                    .opacity(resolvedStyle.isDark ? 0.28 : 0.14)
                    .ignoresSafeArea()
                    .onTapGesture { closeSpeechPanel() }
                    .accessibilityHidden(true)
                    .transition(.opacity)
                readerSpeechPanelChrome
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: speechUI.showsPanel)
        .animation(.easeOut(duration: 0.2), value: isReadingThisBookAloud)
        .animation(.easeOut(duration: 0.2), value: speechFollowSuspended)
    }

    private func closeSpeechPanel() {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { speechUI.showsPanel = false }
    }

    /// 朗读面板（仿 Yuedu-reader 的語音朗讀面板，自行实现）：从底部浮起的圆角玻璃卡片，关掉面板继续朗读。
    private var readerSpeechPanelChrome: some View {
        let paragraphCount = usesOriginalEPUB ? epubSpeech.paragraphs.count : model.paragraphs.count
        return ReaderSpeechPanel(
            speech: speech,
            bookName: book.name,
            author: book.author,
            coverURL: book.displayCoverUrl,
            artwork: readAloud.artwork,
            chapterTitle: speechChapterTitle,
            paragraphCount: paragraphCount,
            // 原书排版按 spine 换章（找下一个有文字的文件要排版，放到点按时再找）。
            canPreviousChapter: usesOriginalEPUB ? epubSpeech.spine > 0 : model.canGoPrevious,
            canNextChapter: usesOriginalEPUB ? true : model.canGoNext,
            multiplier: ReaderSpeechRate.multiplier(rate: ttsSpeechRate, followsSystem: ttsFollowSystem),
            usesSystemVoice: selectedHTTPEngine == nil,
            timerRemaining: speechTimerRemaining,
            stopsAtChapterEnd: readAloud.stopsAtChapterEnd,
            voices: speechVoiceOptions,
            selectedVoiceID: selectedSpeechVoiceID,
            chrome: speechChrome,
            onClose: { closeSpeechPanel() },
            onPlayPause: {
                if speech.isActive { speech.togglePause() } else { toggleSpeech() }
            },
            onPreviousChapter: { moveSpeechToChapter(direction: -1) },
            onNextChapter: { moveSpeechToChapter(direction: 1) },
            onSeekParagraph: { seekSpeechParagraph($0) },
            onRateChange: { changeSpeechRate($0) },
            onSelectTimer: { setSpeechTimer($0) },
            onSelectVoice: { selectSpeechVoice($0) },
            onOpenPlayer: {
                closeSpeechPanel()
                speechUI.showsPlayer = true
            },
            onOpenRoles: { speechUI.showsRoles = true },
            onOpenSettings: {
                closeSpeechPanel()
                showsReaderMenu = false
                quickStyleDestination = .speech
            }
        )
        .frame(maxWidth: .infinity)
    }

    /// 从本章第 index 段重新开始读（面板 / 播放器的进度条）。
    private func seekSpeechParagraph(_ index: Int) {
        if usesOriginalEPUB {
            // 原书排版：段落是引擎文字里的段落，从那一段重新开始读。
            guard epubSpeech.paragraphs.indices.contains(index) else { return }
            let start = EPUBReadingPosition(spine: epubSpeech.spine, offset: epubSpeech.paragraphs[index].range.location)
            speechStartGeneration &+= 1
            epubSpeech.pendingRestart = true
            speech.stop()
            epubSpeech.pendingRestart = false
            configureSpeech()
            startEPUBSpeech(from: start)
            return
        }
        guard model.paragraphs.indices.contains(index) else { return }
        restartSpeech(at: model.paragraphs[index].id)
    }

    private var readerSpeechPlayer: some View {
        ReaderSpeechPlayerView(
            speech: speech,
            bookName: book.name,
            author: book.author,
            coverURL: book.displayCoverUrl,
            chapterTitle: model.title,
            chapterNumber: model.readableNumber(at: model.currentIndex),
            chapterCount: model.readableChapterCount,
            paragraphCount: usesOriginalEPUB ? epubSpeech.paragraphs.count : model.paragraphs.count,
            chapters: model.chapters.enumerated().compactMap { item in
                item.element.isVolume ? nil : ReaderSpeechChapterItem(id: item.offset, title: item.element.title)
            },
            currentChapterIndex: model.currentIndex,
            multiplier: ReaderSpeechRate.multiplier(rate: ttsSpeechRate, followsSystem: ttsFollowSystem),
            timerMinutes: speechTimerRemaining,
            stopsAtChapterEnd: readAloud.stopsAtChapterEnd,
            onRateChange: { changeSpeechRate($0) },
            onSelectTimer: { setSpeechTimer($0) },
            onSeekParagraph: { seekSpeechParagraph($0) },
            onSelectChapter: { speakChapter($0) },
            onOpenSettings: {
                speechUI.showsPlayer = false
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    showsReaderMenu = false
                    quickStyleDestination = .speech
                }
            },
            onStart: { toggleSpeech() },
            onStop: { stopSpeechFromPanel() }
        )
    }

    private func handleQuickStyleAction(_ action: ReaderQuickStyleAction) {
        switch action {
        case .display:
            showsReaderMenu = false
            showsReaderSettings = true
        case .more:
            showsReaderMenu = false
            showsStyleControls = true
        case .spacing:
            break
        case .headerFooter:
            // 参考应用：页眉页脚在阅读页里原地编辑（拖动摆放组件）；原书排版也用同一个编辑层，改动立即画到页面上。
            enterTipEditor()
        default:
            showsReaderMenu = false
            quickStyleDestination = action
        }
    }

    @ViewBuilder
    private func quickStyleSheet(_ destination: ReaderQuickStyleAction) -> some View {
        switch destination {
        case .speech:
            readerSettingsPage(.speech, focus: nil)
        case .titleStyle:
            readerSettingsPage(.theme, focus: .titleStyle)
        case .headerFooter:
            readerSettingsPage(.theme, focus: .headerFooter)
        case .highlight:
            ReadingNavigationStack {
                ReaderHighlightSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("完成") { quickStyleDestination = nil }
                        }
                    }
            }
            .readingLivePreviewSheet()
            .readingPresentationDragIndicator()
        case .bubble:
            ReadingNavigationStack {
                BubbleStyleSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("完成") { quickStyleDestination = nil }
                        }
                    }
            }
            .readingLivePreviewSheet()
            .readingPresentationDragIndicator()
        default:
            readerSettingsPage(.theme, focus: nil)
        }
    }

    /// 进度区：上面一行章节名和本章页码；下面「‹ 滑块 ›」——左右箭头切换章节，
    /// 滑块拖动调整在本章里的位置，松手后跳过去。
    private var readerChapterControls: some View {
        let fraction = scrubFraction ?? (usesOriginalEPUB ? epubBridge.chapterProgression : chapterSliderFraction)
        let pages = max(totalPages, 1)
        let previewPage = min(max(Int((fraction * Double(pages - 1)).rounded()) + 1, 1), pages)
        return VStack(spacing: 2) {
            HStack(spacing: 8) {
                Text(model.title)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Group {
                    if pageAnimation == 3 {
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                    } else {
                        // 原书排版也显示本章（本文件）的页码，和书源书籍一致。
                        Text("\(scrubFraction == nil ? currentPage : previewPage)/\(pages)")
                    }
                }
                .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(readerChromeTint.opacity(0.62))
            .padding(.horizontal, 10)
            .accessibilityElement(children: .combine)
            HStack(spacing: 0) {
                readerChromeIconButton("chevron.left", label: "上一章") { moveChapter(-1) }
                    .disabled(!model.canGoPrevious)
                    .opacity(model.canGoPrevious ? 1 : 0.25)
                Slider(value: Binding(
                    get: { scrubFraction ?? (usesOriginalEPUB ? epubBridge.chapterProgression : chapterSliderFraction) },
                    set: { scrubFraction = min(max($0, 0), 1) }
                ), in: 0...1, onEditingChanged: { editing in
                    if !editing { commitScrub() }
                })
                .tint(appTheme.customization?.progressBarFollowsTheme == true
                      ? ReadingTheme.accent : readerChromeTint.opacity(0.8))
                .disabled(!usesOriginalEPUB && (model.content.isEmpty || model.isLoading))
                .accessibilityLabel("阅读进度")
                .accessibilityValue(chapterProgress.formatted(.percent.precision(.fractionLength(0))))
                readerChromeIconButton("chevron.right", label: "下一章") { moveChapter(1) }
                    .disabled(!model.canGoNext)
                    .opacity(model.canGoNext ? 1 : 0.25)
            }
        }
    }

    /// 松开进度条：按比例换算成本章正文里的字符位置并跳转。
    private func commitScrub() {
        guard let fraction = scrubFraction else { return }
        if usesOriginalEPUB {
            scrubFraction = nil
            let bridge = epubBridge
            Task { await bridge.reader?.go(toChapterProgression: fraction) }
            return
        }
        let length = model.content.utf16.count
        guard length > 0 else { scrubFraction = nil; return }
        let target = fraction >= 0.999 ? max(length - 1, 0) : min(max(Int(Double(length) * fraction), 0), max(length - 1, 0))
        stopSpeechIfNeeded()
        readerJumpPosition = nil
        DispatchQueue.main.async {
            readerJumpPosition = target
            readerPosition = target
            scrubFraction = nil
            saveProgress(immediate: false)
        }
    }

    private func readerChromeIconButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .regular))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func readerChromeAction(_ icon: String, _ title: String, isActive: Bool = false,
                                    item: ThemeReaderToolbarItem? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                readerToolbarIcon(item, symbol: icon)
                    .frame(height: max(26, readerToolbarIconPointSize + 4))
                Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(readerChromeTint.opacity(isActive ? 1 : 0.6))
            }
            .frame(maxWidth: .infinity, minHeight: 50)
            .background {
                if isActive {
                    Capsule().fill(readerChromeTint.opacity(0.1)).padding(.horizontal, 6)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func toggleNightTheme() {
        if resolvedStyle.isDark {
            // 跟随系统深色时手动切回日间：关掉跟随，否则下一次刷新又会变回深色。
            if followSystemDark { followSystemDark = false }
            theme = ReaderStylePreset.isDarkID(previousDayTheme) ? "wechat" : previousDayTheme
        } else {
            previousDayTheme = resolvedStyle.id
            theme = ReaderStylePreset.isDarkID(darkTheme) ? darkTheme : "night"
        }
    }

    private func selectMediaEpisode(_ index: Int) {
        guard model.chapters.indices.contains(index), index != model.currentIndex else { return }
        saveProgress(immediate: true)
        readerJumpPosition = nil
        model.select(index: index)
        readerPosition = 0
    }

    private func moveChapter(_ direction: Int) {
        stopSpeechIfNeeded()
        showsReaderMenu = false
        saveProgress(immediate: true)
        readerJumpPosition = nil
        if direction < 0 { model.goPrevious() } else { model.goNext() }
        readerPosition = model.requestedPosition
    }

    private func requestNextChapter() {
        if pageAnimation == 3 {
            guard model.canGoNext else { isAutoReading = false; return }
            Task { await model.extendContinuousReading(direction: 1, rules: model.usesReplaceRules ? replaceRules.rules : []) }
            return
        }
        guard model.canGoNext, model.hasContinuationWindow else {
            isAutoReading = false
            return
        }
        if model.isContinuationWindowReady {
            isWaitingForNextChapter = false
            readerRenderRevision &+= 1
        } else {
            isWaitingForNextChapter = true
        }
    }

    /// Paged chapter turn. When the neighbouring chapter is already in memory
    /// it swaps in the same frame and animates like an in-chapter page turn;
    /// otherwise the page stays put with a small loading footer until it is
    /// ready, instead of flashing a full-screen loading page.
    private func turnChapterWhenReady(direction: Int, boundaryPosition: Int) {
        guard chapterTurnWait == nil else { return }
        if model.isNeighborReady(direction: direction) {
            performChapterTurn(direction: direction, boundaryPosition: boundaryPosition)
            return
        }
        isWaitingForChapterTurn = true
        let generation = model.chapterLoadGeneration
        chapterTurnWait = Task { @MainActor in
            _ = await model.waitForNeighbor(direction: direction)
            let cancelled = Task.isCancelled
            chapterTurnWait = nil
            isWaitingForChapterTurn = false
            guard !cancelled, generation == model.chapterLoadGeneration else { return }
            performChapterTurn(direction: direction, boundaryPosition: boundaryPosition)
        }
    }

    private func performChapterTurn(direction: Int, boundaryPosition: Int) {
        showsReaderMenu = false
        readerPosition = boundaryPosition
        saveProgress(immediate: true)
        readerJumpPosition = nil
        // Keep every chapter in its own TextKit document. Appending text here
        // makes the absolute UTF-16 offset belong to the previous chapter
        // while progress is saved under the next.
        chapterTurnDirection = direction
        chapterTurnToken &+= 1
        if direction > 0 {
            model.goNext()
            readerPosition = model.requestedPosition
        } else {
            model.goPrevious(position: Int.max)
        }
    }

    private func requestPreviousChapter() {
        guard model.canGoPrevious, model.hasPreviousWindow else { return }
        if model.isPreviousWindowReady {
            advanceToPreparedPreviousChapter()
        } else {
            isWaitingForPreviousChapter = true
        }
    }

    private func advanceToPreparedPreviousChapter() {
        guard model.canGoPrevious, model.hasPreviousWindow, model.isPreviousWindowReady else { return }
        isWaitingForPreviousChapter = false
        saveProgress(immediate: true)
        readerJumpPosition = nil
        let position = max(model.previousContent.utf16.count - 1, 0)
        readerPosition = position
        model.promotePrevious(position: position)
    }

    private func startAutoReading() {
        stopSpeechIfNeeded()
        showsReaderMenu = false
        isAutoReading = true
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = keepScreenOn || isAutoReading
            || (readAloudWakeLock && speech.isSpeaking)
    }

    private func pageDidChange() {
        saveProgress()
        guard enableReadRecord else { return }
        Task { await activity.checkpoint(book) }
    }


    private var autoReadControls: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    AdjustableSlider(
                        title: "自动翻页速度",
                        value: Binding(
                            get: { Double(autoReadSpeed) },
                            set: { autoReadSpeed = max(1, min(Int($0.rounded()), 120)) }
                        ),
                        range: 1...120,
                        step: 1,
                        format: { "\(Int($0))s" }
                    )
                } footer: {
                    Text("数值表示自动阅读一屏所用的秒数，范围 1–120 秒。")
                }
                Section {
                    Button("目录", systemImage: "list.bullet") {
                        showsAutoReadControls = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { showsTableOfContents = true }
                    }
                    Button("开始自动阅读", systemImage: "play.fill") {
                        showsAutoReadControls = false
                        startAutoReading()
                    }
                    Button("主菜单", systemImage: "menubar.rectangle") {
                        showsAutoReadControls = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { showsReaderMenu = true }
                    }
                    Button("停止自动阅读", systemImage: "stop.fill", role: .destructive) {
                        isAutoReading = false
                        showsAutoReadControls = false
                    }
                    Button("设置", systemImage: "gearshape") {
                        showsAutoReadControls = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { showsStyleControls = true }
                    }
                }
            }
            .navigationTitle("自动阅读")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("继续阅读") { showsAutoReadControls = false }
                }
            }
        }
        .readingPresentationDetents([.medium])
    }


    /// 「外观」与「阅读设置」打开同一个阅读设置面板（主题 / 显示 / 朗读），分别停在「主题」「显示」。
    private var styleControls: some View { readerSettingsPanel(.theme) }

    private var readerSettings: some View { readerSettingsPanel(.display) }

    private func readerSettingsPanel(_ tab: ReaderSettingsPage.Tab) -> some View {
        readerSettingsPage(tab, focus: nil)
    }

    private func readerSettingsPage(_ tab: ReaderSettingsPage.Tab, focus: ReaderThemeSettingsSection?) -> some View {
        ReaderSettingsPage(initialTab: tab, focus: focus, context: ReaderSettingsPage.ReaderContext(
            pageAnimation: $pageAnimation,
            displayExtras: AnyView(readerDisplayExtras),
            speechExtras: AnyView(readerSpeechExtras),
            close: closeSettingsPanels,
            isEPUB: usesOriginalEPUB
        ))
        // 固定半屏、不压暗正文：调整时直接看到后面正文的变化。
        .readingLivePreviewSheet()
        .readingPresentationDragIndicator()
    }

    private func closeSettingsPanels() {
        showsStyleControls = false
        showsReaderSettings = false
        quickStyleDestination = nil
    }

    /// 只在阅读页才有的显示项：本章正文、自动阅读、点击区域、亮度。
    @ViewBuilder private var readerDisplayExtras: some View {
        if !usesOriginalEPUB {
        AppearanceGroup("正文", prominent: true) {
            Button {
                editedContent = model.content
                contentEditError = nil
                closeSettingsPanels()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { showsContentEditor = true }
            } label: { AppearanceRowLabel(title: "编辑本章正文", icon: "square.and.pencil") }
            .buttonStyle(.plain)
            .disabled(!model.canEditContent || model.content.isEmpty)
            .opacity(!model.canEditContent || model.content.isEmpty ? 0.45 : 1)
            Button {
                closeSettingsPanels()
                refreshCurrentChapter()
            } label: { AppearanceRowLabel(title: "重新获取本章", icon: "arrow.clockwise") }
            .buttonStyle(.plain)
            .disabled(model.isLoading || !model.canEditContent)
            .opacity(model.isLoading || !model.canEditContent ? 0.45 : 1)
            if !model.canEditContent {
                ReaderSettingsFootnote(text: "本地 TXT 直接读取原文件。本章编辑与网络刷新仅对网络书籍开放。")
            }
        }
        }
        if usesOriginalEPUB {
            AppearanceGroup("正文", prominent: true) {
                Button {
                    closeSettingsPanels()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { openEPUBContentEditor() }
                } label: { AppearanceRowLabel(title: "编辑本章正文", icon: "square.and.pencil") }
                .buttonStyle(.plain)
                let editedPath = epubBridge.reader?.editableContent?.path
                let hasEdits = epubEditRevision >= 0 && editedPath.map { EPUBEditStore.hasEdits(bookUrl: book.bookUrl, path: $0) } == true
                Button {
                    closeSettingsPanels()
                    restoreEPUBOriginalContent(path: editedPath)
                } label: { AppearanceRowLabel(title: "恢复本章原文", icon: "arrow.uturn.backward") }
                .buttonStyle(.plain)
                .disabled(!hasEdits)
                .opacity(hasEdits ? 1 : 0.45)
                ReaderSettingsFootnote(text: "EPUB 的正文编辑保存在本机，按章覆盖显示，不改书的文件。")
            }
        }
        if isLocalEPUB {
            AppearanceGroup("EPUB", prominent: true) {
                AppearanceToggleRow(title: "保留书里的样式", isOn: $epubPublisherStyles)
                AppearanceToggleRow(title: "竖排", isOn: epubVerticalBinding)
                AppearanceToggleRow(title: "从右往左翻页", isOn: epubRightToLeftBinding)
                AppearanceToggleRow(title: "标题使用「章节标题样式」", isOn: $epubTitleStyle)
                ReaderSettingsFootnote(text: "EPUB 使用自研排版引擎：图片、表格、矢量图、章首插图、注音、着重号按原书显示；字号、字重、字体、行距、段距、段落空行、缩进、对齐、边距、主题、页眉页脚、文字底线、简繁转换、替换净化（含 @js 规则、可跨格式匹配）、正则高亮（含字体字号、渐变文字）和翻页方式用阅读设置里的。打开「标题使用章节标题样式」后，书里的章节标题按「章节标题样式」的简单样式（位置、字号增量、加粗、颜色、上下间距）显示。段评气泡来自书源，本地 EPUB 没有。")
            }
        }
        AppearanceGroup("操作", prominent: true) {
            Button {
                closeSettingsPanels()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { showsAutoReadControls = true }
            } label: { AppearanceRowLabel(title: "自动阅读设置", icon: "play.circle", chevron: true) }
            .buttonStyle(.plain)
            Button {
                closeSettingsPanels()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { showsClickActionSettings = true }
            } label: { AppearanceRowLabel(title: "点击区域设置", icon: "square.grid.3x3", chevron: true) }
            .buttonStyle(.plain)
            Button {
                followsSystemBrightness = true
                storedReaderBrightness = 0
                UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
                readerBrightness = brightnessBeforeReading
            } label: { AppearanceRowLabel(title: "跟随系统亮度", icon: "sun.max") }
            .buttonStyle(.plain)
        }
    }

    /// 只在阅读页才有的朗读项：本书单独的朗读引擎、本次定时、朗读状态。
    @ViewBuilder private var readerSpeechExtras: some View {
        AppearanceGroup("本书", prominent: true) {
            AppearancePickerRow(
                title: "本书朗读引擎",
                options: [("__global__", "跟随全局"), ("", "系统 TTS")] + httpTTSEngines.map { (String($0.id), $0.name) },
                selection: bookTTSEngineBinding
            )
            if speechTimerRemaining > 0 {
                ReaderSettingsFootnote(text: "本次朗读还剩 \(speechTimerRemaining) 分钟")
            }
            if let status = speech.roleStatus {
                ReaderSettingsFootnote(text: status)
            }
            if let error = speech.errorMessage {
                Text(error)
                    .font(AppFontStyle.footnote.themed)
                    .foregroundStyle(Color.red)
                    .padding(.horizontal, 6)
            }
        }
    }

    /// 执行书源回调脚本（书评、章评、作家说、作品功能），拿到网址后半屏打开。
    private func openSourceScript(_ script: String) {
        guard reviewPage == nil else { return }
        let model = model
        reviewPage = ReaderReviewPage(
            url: nil,
            bridge: { await model.runSourceBridge($0) },
            loader: { await model.resolveReviewClick(script) }
        )
    }

    private func sourceEventScript(_ event: String) -> String {
        "var event = '\(event)';\n" + model.sourceCallbackScript
    }

    /// 番茄类书源的章评 / 作家说函数：参数是作品 ID 和本章 ID（章节地址里的 q 参数）。
    private func chapterCommentScript(_ function: String) -> String {
        """
        (function () {
          var page = String(baseUrl || '');
          var bookId = typeof currentBookId === 'function' ? currentBookId(page, book) : '';
          var itemId = typeof queryValue === 'function' ? queryValue(page, 'q') : '';
          return \(function).call(this, bookId, itemId);
        }).call(this);
        """
    }

    /// 段评气泡 / 插图点击：网址直接半屏打开；书源回调先在后台执行拿到网址。
    private func openReviewLink(_ url: URL) {
        if url.isFileURL {
            previewImage = ReaderPreviewImage(url: url)
            return
        }
        // 气泡设置 › 交互 › 触感反馈。
        if BubblePreferences.hapticsEnabled { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        guard let script = ReaderInlineMarkup.script(from: url) else {
            reviewPage = ReaderReviewPage(url: url)
            return
        }
        guard reviewPage == nil else { return }
        let model = model
        reviewPage = ReaderReviewPage(
            url: nil,
            bridge: { await model.runSourceBridge($0) },
            loader: { await model.resolveReviewClick(script) }
        )
    }


    private var clickActions: [Int] {
        // Keep persisted action IDs stable; the removed sync action becomes a no-op.
        // 「全屏翻页」：左侧的「上一页」也翻到下一页，单手点哪都往后翻。
        [clickActionTL, clickActionTC, clickActionTR, clickActionML, 0, clickActionMR, clickActionBL, clickActionBC, clickActionBR]
            .map { $0 == 12 ? -1 : $0 }
            .map { fullScreenTurn && $0 == 2 ? 1 : $0 }
    }

    private static let tapActionChoices: [(Int, String)] = [
        (-1, "无动作"), (0, "菜单"), (1, "下一页"), (2, "上一页"),
        (3, "下一章"), (4, "上一章"), (5, "朗读上一段"), (6, "朗读下一段"),
        (7, "添加书签"), (8, "编辑正文"), (9, "替换(启用/禁用)"), (10, "目录"),
        (11, "搜索正文"), (13, "暂停/继续朗读")
    ]

    private var clickActionSettings: some View {
        ReadingNavigationStack {
            VStack(spacing: 8) {
                ForEach(0..<3, id: \.self) { row in
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { column in
                            let index = row * 3 + column
                            VStack(spacing: 8) {
                                Text(["左上", "上中", "右上", "左中", "中央", "右中", "左下", "下中", "右下"][index])
                                    .font(.caption).foregroundStyle(.secondary)
                                if index == 4 {
                                    Text("固定：菜单")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(ReadingTheme.accent)
                                        .frame(maxWidth: .infinity, minHeight: 32)
                                } else {
                                    Picker("动作", selection: clickActionBinding(at: index)) {
                                        ForEach(Self.tapActionChoices, id: \.0) { action in
                                            Text(action.1).tag(action.0)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(6)
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
            .padding(10)
            .navigationTitle("点击区域设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showsClickActionSettings = false }
                }
            }
        }
    }

    private func clickActionBinding(at index: Int) -> Binding<Int> {
        let binding: Binding<Int> = switch index {
        case 0: $clickActionTL
        case 1: $clickActionTC
        case 2: $clickActionTR
        case 3: $clickActionML
        case 5: $clickActionMR
        case 6: $clickActionBL
        case 7: $clickActionBC
        default: $clickActionBR
        }
        return Binding(
            get: { binding.wrappedValue == 12 ? -1 : binding.wrappedValue },
            set: { binding.wrappedValue = $0 }
        )
    }

    private func handleTapAction(_ action: Int) {
        switch action {
        case 0: showsReaderMenu.toggle()
        case 3: if model.canGoNext { moveChapter(1) }
        case 4: if model.canGoPrevious { moveChapter(-1) }
        case 5: speech.previousSegment()
        case 6: speech.nextSegment()
        case 7: addBookmark()
        case 8:
            if usesOriginalEPUB {
                openEPUBContentEditor()
                return
            }
            guard model.canEditContent else { return }
            showsReaderMenu = false
            editedContent = model.content
            contentEditError = nil
            showsContentEditor = true
        case 9:
            showsReaderMenu = false
            let updatedBook = model.toggleReplaceRules(position: readerPosition)
            Task {
                await library.addOrUpdate(updatedBook)
            }
        case 10:
            showsReaderMenu = false
            showsTableOfContents = true
        case 11:
            showsReaderMenu = false
            showsContentSearch = true
        case 13:
            isAutoReading = false
            // 点击区域「朗读」：这本书正在读就暂停 / 继续；没在读（或后台在读别的书）就从本页开始读这本书。
            if isReadingThisBookAloud {
                speech.togglePause()
            } else {
                stopOtherBookSpeech()
                toggleSpeech()
            }
        default: break
        }
    }


    private var contentEditor: some View {
        ReadingNavigationStack {
            VStack(spacing: 0) {
                if usesOriginalEPUB {
                    Text("改动只保存在本机、不改书的文件；图片显示为 ￼，保留即可。点「恢复原文」去掉本章的全部改动。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .padding(.top, 8)
                }
                TextEditor(text: $editedContent)
                    .font(.body.monospaced())
                    .padding(8)
                if let contentEditError {
                    Text(contentEditError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle(model.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showsContentEditor = false }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(usesOriginalEPUB ? "恢复原文" : "重置") { refreshEditorFromSource() }
                    Button("保存") { saveEditedContent() }
                        .disabled(editedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    /// 新规则保存后就地重排当前章节：读缓存正文重新净化，不重新联网，尽量留在原位置。
    private func applyReplaceRulesInPlace() async {
        let position = readerPosition
        await model.reapplyReplaceRules(replaceRules.rules)
        readerPosition = min(position, max(model.content.utf16.count - 1, 0))
        // 原书排版：规则 / 繁简变化会让引擎按新文字重新排版并保留锚点，不再按文字位置跳。
        if !usesOriginalEPUB { readerJumpPosition = readerPosition }
        readerPageRanges = []
        readerRenderRevision &+= 1
    }

    private func refreshCurrentChapter() {
        stopSpeechIfNeeded()
        Task {
            await model.load(rules: replaceRules.rules, forceRefresh: true, prefetchNextChapter: pageAnimation != 3)
            readerPosition = min(readerPosition, model.content.utf16.count)
        }
    }

    private func refreshEditorFromSource() {
        contentEditError = nil
        if usesOriginalEPUB {
            restoreEPUBOriginalContent()
            return
        }
        Task {
            await model.load(rules: replaceRules.rules, forceRefresh: true, prefetchNextChapter: pageAnimation != 3)
            editedContent = model.content
            if let error = model.diagnostics.first(where: { $0.severity == .error }) {
                contentEditError = error.message
            }
        }
    }

    /// 原书排版的编辑正文：打开当前 spine 显示的文字（图片显示为 ￼，保留即可）。
    private func openEPUBContentEditor() {
        guard let content = epubBridge.reader?.editableContent else { return }
        showsReaderMenu = false
        epubEditPath = content.path
        editedContent = content.text
        contentEditError = nil
        showsContentEditor = true
    }

    /// 保存 EPUB 正文编辑：和编辑前的文字比出改动，记进覆盖层；引擎按改动重新排版（格式、图片保留，阅读位置不变）。
    private func saveEPUBEditedContent() {
        guard let path = epubEditPath, let reader = epubBridge.reader, let current = reader.editableContent, current.path == path else {
            contentEditError = "当前章节已变化，请重新打开编辑"
            return
        }
        // 改动按「替换净化之前」的文字记位置：以后净化规则变了、编辑处前后的文字变了也找得到。
        let edits = reader.editableChapter.map { $0.anchoredEdits(to: editedContent) }
            ?? EPUBTextDiff.edits(from: current.text, to: editedContent)
        if !edits.isEmpty {
            EPUBEditStore.append(edits, bookUrl: book.bookUrl, path: path)
            epubEditRevision = UserDefaults.standard.integer(forKey: EPUBEditStore.revisionKey)
            showReaderNotice("已保存本章修改")
        }
        showsContentEditor = false
    }

    /// 本章恢复原文（去掉编辑正文的全部改动）。
    private func restoreEPUBOriginalContent(path: String? = nil) {
        guard let path = path ?? epubEditPath ?? epubBridge.reader?.editableContent?.path else { return }
        EPUBEditStore.clear(bookUrl: book.bookUrl, path: path)
        epubEditRevision = UserDefaults.standard.integer(forKey: EPUBEditStore.revisionKey)
        showsContentEditor = false
        showReaderNotice("已恢复本章原文")
    }

    private func saveEditedContent() {
        contentEditError = nil
        if usesOriginalEPUB {
            saveEPUBEditedContent()
            return
        }
        Task {
            do {
                try await model.saveEditedContent(editedContent)
                readerPosition = min(readerPosition, editedContent.utf16.count)
                showsContentEditor = false
            } catch {
                contentEditError = error.localizedDescription
            }
        }
    }


    private var tableOfContents: some View {
        ReaderTableOfContentsView(
            bookName: book.name,
            chapters: model.chapters,
            currentIndex: model.currentIndex,
            progress: chapterProgress,
            descending: $tocDescending,
            cacheBookURL: model.canEditContent ? book.bookUrl : nil,
            onClose: { showsTableOfContents = false },
            onSelect: { index in
                showsTableOfContents = false
                jumpToChapter(index)
            }
        )
    }

    /// 跳到某一章开头（目录、从阅读页打开的书籍详情里点章节）。
    private func jumpToChapter(_ index: Int) {
        guard model.chapters.indices.contains(index), index != model.currentIndex else { return }
        stopSpeechIfNeeded()
        saveProgress(immediate: true)
        readerJumpPosition = nil
        model.select(index: index)
        readerPosition = 0
    }


    /// 本地 TXT（普通排版的本地书）可以搜全书。
    private var usesWholeBookTextSearch: Bool {
        !usesOriginalEPUB && book.origin == "local"
    }

    /// 全书搜索的任务键：关键字或范围变了重新搜。
    private var textSearchTaskID: String {
        guard usesWholeBookTextSearch, txtSearchWholeBook else { return "" }
        return "book|" + contentSearchQuery
    }

    private var searchesWholeBook: Bool {
        usesOriginalEPUB || (usesWholeBookTextSearch && txtSearchWholeBook)
    }

    private var contentSearchSheet: some View {
        ReadingNavigationStack {
            VStack(spacing: 0) {
                if usesWholeBookTextSearch {
                    Picker("搜索范围", selection: $txtSearchWholeBook) {
                        Text("本章").tag(false)
                        Text("全书").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                contentSearchResultsView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(searchesWholeBook ? "全书搜索" : "正文搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $contentSearchQuery, prompt: searchesWholeBook ? "搜索全书" : "搜索本章")
            .task(id: usesOriginalEPUB ? contentSearchQuery : "") {
                guard usesOriginalEPUB else { return }
                let query = contentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else {
                    epubSearchHits = []
                    epubSearching = false
                    return
                }
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled, let reader = epubBridge.reader else { return }
                epubSearching = true
                let hits = await reader.searchBook(query)
                guard !Task.isCancelled else { return }
                epubSearchHits = hits
                epubSearching = false
            }
            .task(id: textSearchTaskID) {
                await runTextBookSearch()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showsContentSearch = false }
                }
            }
        }
    }

    @ViewBuilder private var contentSearchResultsView: some View {
        if usesOriginalEPUB {
            epubSearchContent
        } else if usesWholeBookTextSearch && txtSearchWholeBook {
            textBookSearchContent
        } else if contentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ReadingUnavailableView("搜索正文", systemImage: "magnifyingglass", description: Text("输入本章正文关键字"))
        } else if contentSearchResults.isEmpty {
            ReadingUnavailableView.search(text: contentSearchQuery)
        } else {
            List(contentSearchResults) { paragraph in
                Button {
                    readerPosition = paragraph.id
                    readerJumpPosition = nil
                    DispatchQueue.main.async { readerJumpPosition = paragraph.id }
                    showsContentSearch = false
                } label: {
                    Text(paragraph.text)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// 本地 TXT 全书搜索的结果：按章列出每一处，点了跳到那一章的那一处。
    @ViewBuilder private var textBookSearchContent: some View {
        if contentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ReadingUnavailableView("全书搜索", systemImage: "magnifyingglass", description: Text("输入关键字，在整本书里查找"))
        } else if txtSearchHits.isEmpty {
            if txtSearching {
                ProgressView("正在搜索…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ReadingUnavailableView.search(text: contentSearchQuery)
            }
        } else {
            List {
                Section {
                    ForEach(txtSearchHits) { hit in
                        Button {
                            showsContentSearch = false
                            jumpToSearchHit(hit, query: contentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines))
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(hit.chapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                textSearchSnippet(hit).foregroundStyle(.primary).lineLimit(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                } footer: {
                    Text(txtSearching ? "正在搜索…" : "共 \(txtSearchHits.count) 处\(txtSearchHits.count >= 300 ? "（只显示前 300 处）" : "")")
                }
            }
        }
    }

    private func textSearchSnippet(_ hit: LocalTextSearchHit) -> Text {
        let snippet = hit.snippet as NSString
        guard NSMaxRange(hit.match) <= snippet.length else { return Text(hit.snippet) }
        return Text(snippet.substring(to: hit.match.location))
            + Text(snippet.substring(with: hit.match)).bold().foregroundColor(ReadingTheme.accent)
            + Text(snippet.substring(from: NSMaxRange(hit.match)))
    }

    private func runTextBookSearch() async {
        let query = contentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard usesWholeBookTextSearch, txtSearchWholeBook, !query.isEmpty else {
            txtSearchHits = []
            txtSearching = false
            return
        }
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard !Task.isCancelled else { return }
        txtSearching = true
        let target = book
        let chapters = model.chapters
        let search = Task.detached(priority: .userInitiated) { () -> [LocalTextSearchHit] in
            (try? LocalBookService.live().searchText(book: target, chapters: chapters, query: query,
                                                     isCancelled: { Task.isCancelled })) ?? []
        }
        let hits = await withTaskCancellationHandler {
            await search.value
        } onCancel: {
            search.cancel()
        }
        guard !Task.isCancelled else { return }
        txtSearchHits = hits
        txtSearching = false
    }

    /// 跳到全书搜索的一处：同一章直接跳；别的章先载入，载入后（`applyPendingSearchJump`）再跳。
    private func jumpToSearchHit(_ hit: LocalTextSearchHit, query: String) {
        guard let index = model.chapters.firstIndex(where: { $0.index == hit.chapterIndex }) else { return }
        pendingSearchQuery = query
        if index == model.currentIndex, !model.isLoading, !model.content.isEmpty {
            applySearchJump(hit)
            return
        }
        stopSpeechIfNeeded()
        saveProgress(immediate: true)
        pendingSearchJump = hit
        readerJumpPosition = nil
        model.select(index: index)
        readerPosition = 0
    }

    private func applyPendingSearchJump() {
        guard let hit = pendingSearchJump, !model.content.isEmpty,
              model.chapters.indices.contains(model.currentIndex),
              model.chapters[model.currentIndex].index == hit.chapterIndex else { return }
        pendingSearchJump = nil
        applySearchJump(hit)
    }

    /// 在显示的正文里找到同一处（按章内序号；替换规则改了正文时退到第一处），跳到它所在的段落。
    private func applySearchJump(_ hit: LocalTextSearchHit) {
        let content = model.content
        guard let location = LocalTextBookSearch.location(of: pendingSearchQuery, occurrence: hit.occurrence, in: content)
                ?? LocalTextBookSearch.location(of: pendingSearchQuery, occurrence: 0, in: content) else { return }
        let target = model.paragraphs.last(where: { $0.id <= location })?.id ?? location
        readerPosition = target
        readerJumpPosition = nil
        DispatchQueue.main.async { readerJumpPosition = target }
    }

    /// 原书排版：在整本书里搜（引擎按 spine 逐个文件找），点结果直接跳到那个字。
    @ViewBuilder private var epubSearchContent: some View {
        if contentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ReadingUnavailableView("全书搜索", systemImage: "magnifyingglass", description: Text("输入关键字，在整本书里查找"))
        } else if epubSearchHits.isEmpty {
            if epubSearching {
                ProgressView("正在搜索…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ReadingUnavailableView.search(text: contentSearchQuery)
            }
        } else {
            List {
                Section {
                    ForEach(epubSearchHits) { hit in
                        Button {
                            showsContentSearch = false
                            let bridge = epubBridge
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 250_000_000)
                                bridge.reader?.jump(to: hit.position)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(hit.chapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                epubSearchSnippet(hit).foregroundStyle(.primary).lineLimit(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                } footer: {
                    Text(epubSearching ? "正在搜索…" : "共 \(epubSearchHits.count) 处\(epubSearchHits.count >= 300 ? "（只显示前 300 处）" : "")")
                }
            }
        }
    }

    private func epubSearchSnippet(_ hit: EPUBNativeReaderController.SearchHit) -> Text {
        let snippet = hit.snippet as NSString
        guard NSMaxRange(hit.match) <= snippet.length else { return Text(hit.snippet) }
        return Text(snippet.substring(to: hit.match.location))
            + Text(snippet.substring(with: hit.match)).bold().foregroundColor(ReadingTheme.accent)
            + Text(snippet.substring(from: NSMaxRange(hit.match)))
    }

    private var contentSearchResults: [ReaderParagraph] {
        let query = contentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return model.paragraphs.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    private var bookmarksSheet: some View {
        ReadingNavigationStack {
            VStack(spacing: 0) {
                if usesOriginalEPUB {
                    Picker("分栏", selection: $bookmarkTab) {
                        Text("书签").tag(0)
                        Text("重点").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                if usesOriginalEPUB && bookmarkTab == 1 {
                    annotationsList
                } else {
                    bookmarksList
                }
            }
            .navigationTitle(usesOriginalEPUB && bookmarkTab == 1 ? "重点" : "书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { showsBookmarks = false } } }
        }
    }

    /// 本书的标注（高亮 / 底线 / 笔记）：点一条跳过去，左滑删除。
    private var annotationsList: some View {
        Group {
            let items = annotationStore.bookUrl == book.bookUrl ? annotationStore.annotations : []
            if items.isEmpty {
                ReadingUnavailableView(
                    "本书还没有重点",
                    systemImage: "highlighter",
                    description: Text("长按正文选中文字，在菜单里选「高亮」「底线」或「笔记」。")
                )
            } else {
                List(items) { annotation in
                    Button {
                        jump(to: annotation)
                    } label: {
                        annotationRow(annotation)
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) { annotationStore.delete(ids: [annotation.id]) }
                    }
                }
            }
        }
    }

    private func annotationRow(_ annotation: BookAnnotation) -> some View {
        let tint = Color(uiColor: annotation.color.uiColor)
        let quote = annotation.text.replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(tint)
                .frame(width: 4)
            VStack(alignment: .leading, spacing: 6) {
                Text(annotation.chapterName.isEmpty ? "未命名章节" : annotation.chapterName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(quote)
                    .underline(annotation.style == .underline, color: tint)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                if let note = annotation.trimmedNote {
                    Label(note, systemImage: "note.text")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func jump(to annotation: BookAnnotation) {
        stopSpeechIfNeeded()
        saveProgress(immediate: true)
        showsBookmarks = false
        let bridge = epubBridge
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            bridge.reader?.jump(to: annotation)
        }
    }

    private var bookmarksList: some View {
            Group {
                let bookmarks = activity.bookmarks(for: book)
                if bookmarks.isEmpty {
                    ReadingUnavailableView(
                        "本书还没有书签",
                        systemImage: "bookmark",
                        description: Text("阅读时点击顶部书签按钮即可记录当前位置。")
                    )
                } else {
                    List(bookmarks) { bookmark in
                        Button {
                            jump(to: bookmark)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(bookmark.chapterName).font(.headline).foregroundStyle(.primary)
                                if !bookmark.bookText.isEmpty {
                                    Text(bookmark.bookText).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                                }
                                Text("位置 \(bookmark.chapterPosition)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) { Task { await activity.removeBookmark(bookmark) } }
                        }
                    }
                }
            }
    }

    private var bookmarksOnCurrentPage: [Bookmark] {
        if usesOriginalEPUB, let reader = epubBridge.reader {
            // 原书排版：按书签记下的引擎位置判断是否在这一页（旧书签没有引擎位置时按文字位置估算）。
            _ = currentPage
            let bookmarks = activity.bookmarks(for: book)
            let precise = bookmarks.filter { bookmark in
                EPUBReadingPosition(json: bookmark.epubLocation).map { reader.isOnCurrentPage($0) } ?? false
            }
            let legacy = model.bookmarks(at: readerPosition, in: bookmarks.filter { EPUBReadingPosition(json: $0.epubLocation) == nil },
                                         pageRange: nil)
            return precise + legacy
        }
        let page = currentPage - 1
        let range = pageAnimation != 3 && readerPageRanges.indices.contains(page) ? readerPageRanges[page] : nil
        return model.bookmarks(at: readerPosition, in: activity.bookmarks, pageRange: range)
    }

    private var bookmarkSaved: Bool { !bookmarksOnCurrentPage.isEmpty }

    /// 书签按钮是开关：当前页没有书签时添加，已有书签时再点一次取消（删除这一页上的书签）。
    private func toggleBookmark() {
        guard !isSavingBookmark else { return }
        let existing = bookmarksOnCurrentPage
        guard !existing.isEmpty else {
            addBookmark()
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        isSavingBookmark = true
        Task {
            defer { isSavingBookmark = false }
            await activity.removeBookmarks(existing)
        }
    }

    private func addBookmark() {
        guard !isSavingBookmark, !bookmarkSaved, let chapter = model.currentChapter else { return }
        let currentBook = book
        let position = readerPosition
        let content = model.content
        // 原书排版：书签同时记下引擎里的精确位置（spine + 字符偏移），跳回时不靠比例换算。
        let epubLocation = usesOriginalEPUB ? epubBridge.reader?.currentPageStart.json : nil
        isSavingBookmark = true
        Task {
            defer { isSavingBookmark = false }
            await activity.addBookmark(
                book: currentBook,
                chapter: chapter,
                position: position,
                content: content,
                epubLocation: epubLocation
            )
        }
    }

    /// 下拉加入书签（Yuedu「下拉加入书签」）：这一页还没有书签时加上，已有时只提示。
    private func pullDownToBookmark() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if bookmarkSaved {
            showReaderNotice("这一页已有书签")
            return
        }
        addBookmark()
        showReaderNotice("已添加书签")
    }

    private func jump(to bookmark: Bookmark) {
        guard let index = bookmark.resolvedChapterIndex(in: model.chapters) else { return }
        stopSpeechIfNeeded()
        saveProgress(immediate: true)
        model.select(index: index, position: bookmark.chapterPosition)
        readerPosition = bookmark.chapterPosition
        readerJumpPosition = nil
        showsBookmarks = false
        if usesOriginalEPUB {
            let bridge = epubBridge
            if let position = EPUBReadingPosition(json: bookmark.epubLocation) {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    bridge.reader?.jump(to: position)
                }
            } else {
                // 旧书签只有文本位置：用书签摘录在引擎文字里找。
                let excerpt = String(bookmark.bookText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    bridge.reader?.go(toText: excerpt, fraction: 0)
                }
            }
        }
    }


    private func saveProgress(immediate: Bool = false) {
        // 朗读中翻到别处在看：进度由朗读会话按读到的段落存（App 被关掉再打开还在朗读那里），这里不存翻到的页。
        if speechFollowSuspended, isReadingThisBookAloud { return }
        if usesOriginalEPUB {
            // 原书排版：存引擎里的精确位置，不用文字页的字符位置（否则会把原书排版的位置冲掉）。
            let currentBook = book
            epubBridge.flush { chapter, json in
                Task { @MainActor [weak library] in
                    await library?.updateProgress(for: currentBook, chapter: chapter, epubLocation: json)
                }
            }
            return
        }
        guard let chapter = model.currentChapter else { return }
        let position = readerPosition
        let currentBook = book
        progressSaveGeneration &+= 1
        progressSaveTask?.cancel()
        progressSaveTask = Task { @MainActor [weak library] in
            if !immediate { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard !Task.isCancelled, let library else { return }
            await library.updateProgress(for: currentBook, chapter: chapter, position: position)
        }
    }


    private func stopSpeechIfNeeded() {
        speechStartGeneration &+= 1
        if speech.isActive { speech.stop() }
    }

    private func restartSpeechAfterReaderLayoutChange() {
        readerPageRanges = []
        guard speech.isActive else { return }
        speechStartGeneration &+= 1
        speech.stop()
        configureSpeech()
        startConfiguredSpeech()
    }

    private func toggleSpeech() {
        isAutoReading = false
        configureSpeech()
        if speech.isActive {
            speechStartGeneration &+= 1
            speech.stop()
            readAloud.cancelSleepTimer()
            return
        }
        scheduleSpeechTimer()
        startConfiguredSpeech()
    }

    /// 底栏「朗读」（仿 Yuedu-reader）：没在朗读就从本页第一行开始读，菜单收起、浮出朗读胶囊；
    /// 正在朗读时打开朗读面板（停止在胶囊和面板里）。
    private func tapSpeechButton() {
        showsQuickStyle = false
        showsBookActions = false
        if isReadingThisBookAloud {
            openSpeechPanel()
        } else {
            // 别的书正在后台朗读：先停掉它（先停再登记这本书，那本书最后的进度才存得上），再从这本书的本页开始读。
            stopOtherBookSpeech()
            toggleSpeech()
            showsReaderMenu = false
        }
    }

    private func stopOtherBookSpeech() {
        guard speech.isActive else { return }
        speechStartGeneration &+= 1
        speech.stop()
        readAloud.cancelSleepTimer()
    }

    /// 朗读面板：轻点朗读胶囊的封面，或朗读时再点「朗读」。
    private func openSpeechPanel() {
        showsQuickStyle = false
        showsBookActions = false
        if !speech.isActive { toggleSpeech() }
        showsReaderMenu = false
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { speechUI.showsPanel = true }
    }

    private func stopSpeechFromPanel() {
        speechStartGeneration &+= 1
        speech.stop()
        readAloud.cancelSleepTimer()
        readAloud.stopsAtChapterEnd = false
        speechUI.showsPanel = false
    }

    private func changeSpeechRate(_ multiplier: Double) {
        ttsFollowSystem = false
        ttsSpeechRate = ReaderSpeechRate.rate(for: multiplier)
        speech.updateRate(followsSystem: false, rate: ttsSpeechRate)
    }

    /// 定时关闭：分钟数；-1 表示本章读完停止；0 关闭定时。
    private func setSpeechTimer(_ minutes: Int) {
        readAloud.cancelSleepTimer()
        readAloud.stopsAtChapterEnd = minutes < 0
        guard minutes > 0 else { return }
        scheduleSpeechTimer(minutes: minutes)
    }

    private var speechVoiceOptions: [ReaderVoiceOption] {
        var items = [ReaderVoiceOption(id: "sys:", title: "系统默认", group: "系统语音")]
        items += SpeechVoiceCatalog.chineseVoices.map { voice in
            let region: String = switch voice.language {
            case "zh-CN": "普通话"
            case "zh-HK": "粤语"
            case "zh-TW": "台湾"
            default: voice.language
            }
            return ReaderVoiceOption(id: "sys:" + voice.identifier, title: "\(voice.name) (\(region))", group: "系统语音")
        }
        items += httpTTSEngines.map { ReaderVoiceOption(id: "http:\($0.id)", title: $0.name, group: "在线朗读") }
        return items
    }

    private var selectedSpeechVoiceID: String {
        if let engine = selectedHTTPEngine { return "http:\(engine.id)" }
        return "sys:" + systemTTSVoice
    }

    /// 「切换语音」：本书单独设过引擎就改本书的，否则改全局；正在朗读时从当前段落换声音接着读。
    private func selectSpeechVoice(_ id: String) {
        let engine: String
        if id.hasPrefix("http:") {
            engine = String(id.dropFirst(5))
        } else {
            engine = ""
            systemTTSVoice = String(id.dropFirst(4))
        }
        if model.book.readConfig?.ttsEngine != nil {
            let updated = model.setTTSEngine(engine)
            Task { await library.addOrUpdate(updated) }
        } else {
            appTTSEngine = engine
        }
        restartSpeechAtCurrentParagraph()
    }

    /// 从正在读的段落重新开始（换声音、角色重新分析后）。
    private func restartSpeechAtCurrentParagraph() {
        guard speech.isActive else { return }
        let index = speech.currentSegmentIndex
        if usesOriginalEPUB {
            let start = epubSpeech.paragraphs.indices.contains(index) ? epubSpeech.paragraphs[index].range.location : nil
            speechStartGeneration &+= 1
            epubSpeech.pendingRestart = true
            speech.stop()
            epubSpeech.pendingRestart = false
            configureSpeech()
            startEPUBSpeech(from: start.map { EPUBReadingPosition(spine: epubSpeech.spine, offset: $0) })
            return
        }
        let position = model.paragraphs.indices.contains(index)
            ? max(model.paragraphs[index].id, speechUI.firstSegmentStart ?? 0)
            : readerPosition
        restartSpeech(at: position)
    }

    private func restartSpeech(at position: Int) {
        speechStartGeneration &+= 1
        speech.stop()
        readerPosition = min(max(position, 0), model.content.utf16.count)
        configureSpeech()
        startConfiguredSpeech(from: readerPosition)
    }

    /// 播放器目录里选一章：跳到那一章，从章首开始朗读。
    private func speakChapter(_ index: Int) {
        guard model.chapters.indices.contains(index) else { return }
        speechStartGeneration &+= 1
        speech.stop()
        saveProgress(immediate: true)
        resumesSpeechAfterChapterLoad = true
        readerJumpPosition = nil
        model.select(index: index)
        readerPosition = 0
    }

    /// 朗读起点：当前页第一个字。翻页模式按本页的排版范围取页首，滚动模式取屏幕顶部的字。
    /// （之前取「包含页首的那一段」的段首，这一段如果从上一页开始，就会翻回上一页从末尾那一行读起。）
    private var speechStartPosition: Int {
        if pageAnimation != 3, !usesOriginalEPUB,
           let range = readerPageRanges.first(where: { readerPosition >= $0.location && readerPosition < NSMaxRange($0) }) {
            return range.location
        }
        return readerPosition
    }

    private func startConfiguredSpeech(from explicitPosition: Int? = nil) {
        // 原书排版：按引擎自己的文字，从当前页第一个字开始逐段读，读到哪翻到哪，读完接着读下一个文件。
        // 每次开始都登记到应用级会话（章节读完由它接着读，音频模式、换章后自动开始的朗读也一样）。
        configureSpeech()
        if usesOriginalEPUB {
            startEPUBSpeech(from: nil)
            return
        }
        if readAloudByPage && !usesOriginalEPUB {
            guard !readerPageRanges.isEmpty else {
                guard !model.content.isEmpty else { return }
                let generation = speechStartGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    guard generation == speechStartGeneration,
                          readAloudByPage,
                          !speech.isSpeaking,
                          !speech.isPaused else { return }
                    startConfiguredSpeech()
                }
                return
            }
            let position = explicitPosition ?? readerPosition
            let pageIndex = readerPageRanges.firstIndex { position < NSMaxRange($0) }
                ?? max(readerPageRanges.count - 1, 0)
            speechPageIndex = pageIndex
            speakPage(at: pageIndex, from: explicitPosition ?? readerPageRanges[pageIndex].location)
            return
        }
        var position = explicitPosition ?? speechStartPosition
        // 上次在这本书朗读到的段落就在这一页上（比如 App 被关掉后重新打开）：从那一段接着读，不从页首重读。
        if explicitPosition == nil, let resume = ReadAloudResumeStore.load(bookUrl: book.bookUrl),
           resume.chapter == model.currentIndex, resume.position > position, isTextPositionVisible(resume.position) {
            position = resume.position
        }
        let start = model.paragraphs.lastIndex(where: { $0.id <= position }) ?? 0
        var lines = model.paragraphs.indices.contains(start) ? model.paragraphs[start...].map(\.text) : []
        speechUI.firstSegmentStart = nil
        if model.paragraphs.indices.contains(start), !lines.isEmpty {
            // 起点在段落中间（这一段从上一页开始）：第一段只读本页这部分。
            let paragraph = model.paragraphs[start]
            let offset = position - paragraph.id
            let length = (paragraph.text as NSString).length
            if offset > 0, offset < length {
                let rest = (paragraph.text as NSString).substring(from: offset)
                if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines[0] = rest
                    speechUI.firstSegmentStart = position
                    speechUI.firstSegmentParagraph = start
                }
            }
        }
        let text = lines.isEmpty ? model.content : lines.joined(separator: "\n")
        if let engine = selectedHTTPEngine {
            speech.speakHTTP(
                engine: engine,
                text: text,
                continuesAcrossChapters: true,
                segmentIndexOffset: start
            )
            prefetchNextChapterSpeech(engine: engine)
        } else {
            speech.speak(text, continuesAcrossChapters: true, segmentIndexOffset: start)
        }
    }

    private func speakPage(at index: Int, from position: Int? = nil) {
        guard readerPageRanges.indices.contains(index) else {
            continueSpeechToNextChapter()
            return
        }
        let range = readerPageRanges[index]
        let start = min(max(position ?? range.location, range.location), NSMaxRange(range))
        let pageRange = NSRange(location: start, length: max(NSMaxRange(range) - start, 0))
        guard pageRange.length > 0 else {
            continueSpeechToNextPage()
            return
        }
        let pageText = (model.content as NSString).substring(with: pageRange)
        if let engine = selectedHTTPEngine {
            speech.speakHTTP(
                engine: engine,
                text: pageText,
                continuesAcrossChapters: true,
                segmentIndexOffset: 0
            )
        } else {
            speech.speak(pageText, continuesAcrossChapters: true, segmentIndexOffset: 0)
        }
    }

    private func continueSpeechToNextPage() {
        guard readAloudByPage, readerPageRanges.indices.contains(speechPageIndex) else {
            continueSpeechToNextChapter()
            return
        }
        guard readerPageRanges.indices.contains(speechPageIndex + 1) else {
            if !speechFollowSuspended { readerPosition = NSMaxRange(readerPageRanges[speechPageIndex]) }
            continueSpeechToNextChapter()
            return
        }
        speechPageIndex += 1
        let nextPosition = readerPageRanges[speechPageIndex].location
        if !speechFollowSuspended {
            // 按页朗读读完一页翻到下一页；用户翻到别处在看时不翻（接着读下一页的声音）。
            speechFollowJumpTarget = nextPosition
            readerPosition = nextPosition
            readerJumpPosition = nextPosition
        }
        speakPage(at: speechPageIndex)
    }

    private func prefetchNextChapterSpeech(engine: HttpTTS) {
        Task {
            guard let content = await model.nextSpeechContent(
                rules: model.usesReplaceRules ? replaceRules.rules : []
            ), selectedHTTPEngine?.id == engine.id else { return }
            speech.prefetchHTTP(engine: engine, text: content, limit: 10)
        }
    }

    private func continueSpeechToNextChapter() {
        if readAloud.stopsAtChapterEnd {
            // 定时「本章结束」：读完这一章就停。
            readAloud.stopsAtChapterEnd = false
            speechStartGeneration &+= 1
            speech.stop()
            return
        }
        guard model.canGoNext else {
            readAloud.cancelSleepTimer()
            speech.stop()
            return
        }
        saveProgress(immediate: true)
        speech.beginWaitingForNextChapter()
        resumesSpeechAfterChapterLoad = true
        readerJumpPosition = nil
        model.goNext()
        readerPosition = model.requestedPosition
    }

    private func moveSpeechToChapter(direction: Int) {
        if usesOriginalEPUB {
            guard let reader = epubBridge.reader,
                  let spine = reader.nextReadableSpine(after: epubSpeech.spine, direction: direction < 0 ? -1 : 1) else { return }
            epubSpeech.pendingRestart = true
            speech.stop()
            epubSpeech.pendingRestart = false
            let position = EPUBReadingPosition(spine: spine, offset: 0)
            reader.jump(to: position)
            startEPUBSpeech(from: position)
            return
        }
        let canMove = direction < 0 ? model.canGoPrevious : model.canGoNext
        guard canMove else { return }
        saveProgress(immediate: true)
        readerJumpPosition = nil
        if readAloudByPage {
            speech.stop()
            resumesSpeechAfterChapterLoad = true
            if direction < 0 { model.goPrevious() } else { model.goNext() }
            readerPosition = model.requestedPosition
            return
        }
        // 按段朗读：应用级会话换章并接着读（和后台朗读同一条路）。
        readAloud.moveChapter(direction)
        readerPosition = model.requestedPosition
    }

    // MARK: 原书排版朗读

    private func startEPUBSpeech(from position: EPUBReadingPosition?, keepsFollowState: Bool = false) {
        guard let reader = epubBridge.reader else { return }
        // 重新开始朗读（不是读完接着读下一章）：从这里起重新跟读。
        if !keepsFollowState {
            reader.endSpeechFollow()
            if speechFollowSuspended { speechFollowSuspended = false }
        }
        wireEPUBSpeechFollow(reader)
        var start = position ?? reader.currentPageStart
        // 上次在这本书朗读到的段落就在当前这一页上：从那一段接着读，不从页首重读。
        if position == nil, let resume = ReadAloudResumeStore.load(bookUrl: book.bookUrl),
           resume.chapter == start.spine, resume.position > start.offset,
           reader.isOnCurrentPage(spine: resume.chapter, offset: resume.position) {
            start = EPUBReadingPosition(spine: resume.chapter, offset: resume.position)
        }
        var paragraphs = reader.speechParagraphs(from: start)
        // 当前文件没有可读的文字（封面、插图页）：从下一个有文字的文件开始。
        if paragraphs.isEmpty, let next = reader.nextReadableSpine(after: start.spine) {
            start = EPUBReadingPosition(spine: next, offset: 0)
            reader.jump(to: start)
            paragraphs = reader.speechParagraphs(from: start)
        }
        guard !paragraphs.isEmpty else { return }
        epubSpeech.spine = start.spine
        epubSpeech.paragraphs = paragraphs.map { EPUBSpeechSession.Paragraph(text: $0.text, range: $0.range) }
        epubSpeech.currentIndex = 0
        // 和书源书、TXT 同一种跟读样式：正在读的句段改用高亮色的文字（不再是半透明色块）。
        reader.speechHighlightColor = speechHighlightColor ?? .systemRed
        readAloud.updateChapterTitle(reader.speechProgress(spine: start.spine, offset: start.offset).title)
        let text = paragraphs.map { $0.text }.joined(separator: "\n")
        if let engine = selectedHTTPEngine {
            speech.speakHTTP(engine: engine, text: text, continuesAcrossChapters: true, segmentIndexOffset: 0)
            readAloud.prefetchNextEPUB(reader: reader, after: start.spine, engine: engine)
        } else {
            speech.speak(text, continuesAcrossChapters: true, segmentIndexOffset: 0)
        }
        followEPUBSpeech(segment: speech.currentSegmentIndex)
    }

    /// 开始读某一段：翻到这一段所在的页，并高亮这一段（用户翻到别处在看时只高亮、不翻页）。
    private func followEPUBSpeech(segment index: Int) {
        guard isReadingThisBookAloud, epubSpeech.paragraphs.indices.contains(index), let reader = epubBridge.reader else { return }
        wireEPUBSpeechFollow(reader)
        let paragraph = epubSpeech.paragraphs[index]
        epubSpeech.currentIndex = index
        // 朗读中切换了浅色 / 深色主题：下一段按当前主题的高亮色画。
        if let color = speechHighlightColor, !reader.speechHighlightColor.isEqual(color) { reader.speechHighlightColor = color }
        reader.setSpeechHighlight(spine: epubSpeech.spine, range: speechHighlightEnabled ? paragraph.range : nil)
        reader.follow(spine: epubSpeech.spine, offset: paragraph.range.location)
    }

    // MARK: 朗读跟读（用户翻页时暂停跟读，参考 Yuedu-reader）

    private func wireEPUBSpeechFollow(_ reader: EPUBNativeReaderController) {
        guard reader.onSpeechFollowSuspended == nil else { return }
        reader.onSpeechFollowSuspended = { suspended in
            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.2)) { speechFollowSuspended = suspended }
            }
        }
    }

    private func endSpeechFollow() {
        speechFollowJumpTarget = nil
        epubBridge.reader?.endSpeechFollow()
        if speechFollowSuspended {
            withAnimation(.easeOut(duration: 0.2)) { speechFollowSuspended = false }
        }
    }

    /// 正在朗读的文字位置（文字排版）。
    private var textSpeechPosition: Int? {
        let index = speech.currentSegmentIndex
        guard model.paragraphs.indices.contains(index) else { return nil }
        if speechUI.firstSegmentParagraph == index, let start = speechUI.firstSegmentStart { return start }
        return model.paragraphs[index].id
    }

    /// 这个位置是不是在当前屏幕上（翻页：同一页；滚动：屏幕顶部往下一屏左右）。
    private func isTextPositionVisible(_ target: Int, from position: Int? = nil) -> Bool {
        let top = position ?? readerPosition
        if pageAnimation == 3 || readerPageRanges.isEmpty {
            return target >= top - 40 && target <= top + 900
        }
        guard let page = readerPageRanges.first(where: { top >= $0.location && top < NSMaxRange($0) }) else { return false }
        return target >= page.location && target < NSMaxRange(page)
    }

    /// 文字排版翻页 / 滚动后：不是跟读跳的、又离开了朗读那一页，就暂停跟读；翻回来就恢复。
    private func noteTextSpeechFollowPosition(_ position: Int) {
        guard !usesOriginalEPUB, isReadingThisBookAloud, !speech.isWaitingForChapter,
              Date() >= speechFollowGraceUntil else { return }
        if let jump = speechFollowJumpTarget {
            speechFollowJumpTarget = nil
            if isTextPositionVisible(jump, from: position) { return }
        }
        let target: Int?
        if readAloudByPage {
            target = readerPageRanges.indices.contains(speechPageIndex) ? readerPageRanges[speechPageIndex].location : nil
        } else {
            target = textSpeechPosition
        }
        guard let target else { return }
        let away = !isTextPositionVisible(target, from: position)
        if away != speechFollowSuspended {
            withAnimation(.easeOut(duration: 0.2)) { speechFollowSuspended = away }
        }
    }

    /// 「回到朗读位置」：恢复跟读并翻回正在读的地方。
    private func resumeSpeechFollow() {
        withAnimation(.easeOut(duration: 0.2)) { speechFollowSuspended = false }
        if usesOriginalEPUB {
            epubBridge.reader?.resumeSpeechFollow()
            return
        }
        let target: Int?
        if readAloudByPage {
            target = readerPageRanges.indices.contains(speechPageIndex) ? readerPageRanges[speechPageIndex].location : nil
        } else {
            target = textSpeechPosition
        }
        guard let target else { return }
        speechFollowJumpTarget = target
        readerJumpPosition = nil
        DispatchQueue.main.async { readerJumpPosition = target }
    }

    /// 「从本页开始读」：从当前这一页的第一个字重新开始朗读。
    private func restartSpeechFromVisiblePage() {
        withAnimation(.easeOut(duration: 0.2)) { speechFollowSuspended = false }
        if usesOriginalEPUB, let reader = epubBridge.reader {
            reader.endSpeechFollow()
            speechStartGeneration &+= 1
            epubSpeech.pendingRestart = true
            speech.stop()
            epubSpeech.pendingRestart = false
            configureSpeech()
            startEPUBSpeech(from: reader.currentPageStart)
            return
        }
        restartSpeech(at: speechStartPosition)
    }

    /// 翻离朗读位置时浮在底部的小胶囊：回到朗读位置 / 从本页开始读。
    @ViewBuilder private var speechFollowPrompt: some View {
        if speechFollowSuspended, isReadingThisBookAloud, !speechUI.showsPanel {
            HStack(spacing: 8) {
                Button { resumeSpeechFollow() } label: {
                    Label("回到朗读位置", systemImage: "arrow.uturn.backward")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("reader.speechFollow.back")
                Divider().frame(height: 18).overlay(Color.white.opacity(0.18))
                Button { restartSpeechFromVisiblePage() } label: {
                    Label("从本页开始读", systemImage: "headphones")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("reader.speechFollow.here")
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.black.opacity(0.55), in: Capsule())
            .padding(.bottom, showsReaderMenu ? 150 : 44)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// 系统语音逐词回调：长段落读到下一页时翻页。
    private func followEPUBSpokenRange(index: Int, range: NSRange, spoken: String) {
        guard isReadingThisBookAloud else { return }
        guard usesOriginalEPUB else {
            highlightTextSentence(index: index, range: range, spoken: spoken)
            return
        }
        guard epubSpeech.paragraphs.indices.contains(index), let reader = epubBridge.reader else { return }
        let paragraph = epubSpeech.paragraphs[index]
        let local = Self.spokenLocation(in: paragraph.text, spoken: spoken, range: range)
        let offset = paragraph.range.location + min(local, max(paragraph.range.length - 1, 0))
        // 逐句高亮（参考 Yuedu-reader）：系统语音读到哪一句就只高亮那一句。
        if speechHighlightEnabled {
            let sentence = Self.sentenceRange(in: paragraph.text, at: local)
            reader.setSpeechHighlight(spine: epubSpeech.spine,
                                      range: NSRange(location: paragraph.range.location + sentence.location, length: sentence.length))
        }
        reader.follow(spine: epubSpeech.spine, offset: offset)
    }

    /// 普通排版：系统语音读到哪一句就高亮那一句（只在换句时刷新，不是每个字都刷新阅读页）。
    private func highlightTextSentence(index: Int, range: NSRange, spoken: String) {
        guard speechHighlightEnabled, !readAloudByPage, model.paragraphs.indices.contains(index) else { return }
        let paragraph = model.paragraphs[index]
        let local = Self.spokenLocation(in: paragraph.text, spoken: spoken, range: range)
        let sentence = Self.sentenceRange(in: paragraph.text, at: local)
        let absolute = NSRange(location: paragraph.id + sentence.location, length: sentence.length)
        if speechSentenceRange != absolute { speechSentenceRange = absolute }
    }

    /// 朗读文字是清理过的段落（去掉首尾空白、从段中开始时只是后半段）：按开头几个字找回它在原段落里的起点。
    static func spokenLocation(in text: String, spoken: String, range: NSRange) -> Int {
        let source = text as NSString
        let spokenText = spoken as NSString
        let probe = spokenText.substring(to: min(6, spokenText.length))
        let found = probe.isEmpty ? NSNotFound : source.range(of: probe).location
        let base = found == NSNotFound ? 0 : found
        return min(base + range.location, max(source.length - 1, 0))
    }

    /// 包含这个位置的那一句（以。！？!?…；和换行断句，句末的引号、括号算在这一句里）。
    static func sentenceRange(in text: String, at location: Int) -> NSRange {
        let source = text as NSString
        let length = source.length
        guard length > 0 else { return NSRange(location: 0, length: 0) }
        let enders: Set<unichar> = Set("。！？!?…；;\n".utf16)
        let closers: Set<unichar> = Set("”’」』）)】》\"'".utf16)
        let at = min(max(location, 0), length - 1)
        var start = at
        while start > 0, !enders.contains(source.character(at: start - 1)) { start -= 1 }
        // 前一句末尾的引号、括号不算这一句。
        while start < at, closers.contains(source.character(at: start)) { start += 1 }
        var end = at
        while end < length, !enders.contains(source.character(at: end)) { end += 1 }
        while end < length, enders.contains(source.character(at: end)) { end += 1 }
        while end < length, closers.contains(source.character(at: end)) { end += 1 }
        return NSRange(location: start, length: max(end - start, 1))
    }

    private func continueEPUBSpeechToNextSpine() {
        guard let reader = epubBridge.reader else { return }
        if readAloud.stopsAtChapterEnd {
            readAloud.stopsAtChapterEnd = false
            speechStartGeneration &+= 1
            speech.stop()
            reader.setSpeechHighlight(spine: epubSpeech.spine, range: nil)
            return
        }
        guard let next = reader.nextReadableSpine(after: epubSpeech.spine) else {
            reader.setSpeechHighlight(spine: epubSpeech.spine, range: nil)
            readAloud.cancelSleepTimer()
            speech.stop()
            return
        }
        let position = EPUBReadingPosition(spine: next, offset: 0)
        // 用户翻到别处在看：读下一章但不把页面拉过去。
        if !speechFollowSuspended { reader.jump(to: position) }
        startEPUBSpeech(from: position, keepsFollowState: true)
    }

    private func scheduleSpeechTimer(minutes: Int? = nil) {
        readAloud.startSleepTimer(minutes: minutes ?? ttsTimer)
    }

    /// 阅读页在屏幕上时的朗读回调：上一章 / 下一章、逐词跟读翻页、锁屏停止；读完一章 / 一页时原书排版和按页朗读由阅读页接着读。
    private func installSpeechCallbacks() {
        speech.onNextChapter = { moveSpeechToChapter(direction: 1) }
        speech.onPreviousChapter = { moveSpeechToChapter(direction: -1) }
        speech.onSpokenRange = { index, range, spoken in followEPUBSpokenRange(index: index, range: range, spoken: spoken) }
        speech.onRemoteStop = {
            readAloud.cancelSleepTimer()
            resumesSpeechAfterChapterLoad = false
        }
        readAloud.readerFinishHandler = { handleSpeechFinishedInReader() }
    }

    /// 读完一章 / 一页：原书排版（翻页跟读）和按页朗读由阅读页接着读；按段朗读交给应用级会话取下一章（后台也能接着读）。
    private func handleSpeechFinishedInReader() -> Bool {
        if usesOriginalEPUB {
            guard epubBridge.reader != nil else { return false }
            continueEPUBSpeechToNextSpine()
            return true
        }
        if readAloudByPage {
            if let position = readAloud.takePageResumePosition() {
                // 关掉又打开了阅读页：接着读刚才那一页之后的部分（重新算出是第几页）。
                if position >= model.content.utf16.count {
                    continueSpeechToNextChapter()
                } else {
                    startConfiguredSpeech(from: position)
                }
                return true
            }
            continueSpeechToNextPage()
            return true
        }
        return false
    }

    private func configureSpeech() {
        speechFollowGraceUntil = Date().addingTimeInterval(0.8)
        speechFollowJumpTarget = nil
        if speechFollowSuspended { speechFollowSuspended = false }
        // 登记到应用级会话：读完一章由它接着读（关掉阅读页后也是），锁屏封面也由它加载。
        readAloud.begin(book: book, source: model.source, model: usesOriginalEPUB ? nil : model,
                        bridge: usesOriginalEPUB ? epubBridge : nil, epubMode: usesOriginalEPUB, library: library,
                        rules: replaceRules.rules, engine: selectedHTTPEngine,
                        chapterTitle: usesOriginalEPUB ? (epubBridge.chapter?.title ?? model.title) : model.title)
        installSpeechCallbacks()
        speech.allowsRoleAnalysis = true
        speech.availableHTTPEngines = httpTTSEngines
        speech.configure(
            followsSystemRate: ttsFollowSystem,
            speechRate: ttsSpeechRate,
            readByPage: readAloudByPage && !usesOriginalEPUB,
            streamsHTTPAudio: streamReadAloudAudio,
            voiceIdentifier: systemTTSVoice,
            ignoresAudioFocus: ignoreAudioFocus,
            pausesForPhoneCalls: pauseReadAloudWhilePhoneCalls,
            mediaButtonPerNext: mediaButtonPerNext,
            bookName: model.book.name,
            chapterTitle: model.title,
            author: model.book.author
        )
    }

    private static func globalPageAnimation() -> Int {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "pageAnim") == nil,
           let legacy = defaults.object(forKey: "readerPageAnimation") as? NSNumber {
            defaults.set(legacy.intValue, forKey: "pageAnim")
        }
        return defaults.integer(forKey: "pageAnim")
    }

    private var selectedHTTPEngine: HttpTTS? {
        let value = model.book.readConfig?.ttsEngine ?? appTTSEngine
        guard let id = Int64(value) else { return nil }
        return httpTTSEngines.first { $0.id == id }
    }

    private var systemTTSVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("zh") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var bookTTSEngineBinding: Binding<String> {
        Binding(
            get: { model.book.readConfig?.ttsEngine ?? "__global__" },
            set: { value in
                let updated = model.setTTSEngine(value == "__global__" ? nil : value)
                Task { await library.addOrUpdate(updated) }
            }
        )
    }

    private func loadHTTPEngines() async {
        guard let database = try? LegadoDatabase(url: LegadoDatabase.defaultURL()) else { return }
        let repository = SQLiteConfigurationRepository(database: database)
        var values = (try? await repository.loadHttpTTS()) ?? []
        // 阅读页只读不写数据库（打开书时不和书架进度写入抢连接）；旧预设只在内存里换成新版。
        values = HttpTTSLibraryModel.upgradingBundledPresets(values)
        if values.isEmpty,
           let url = Bundle.main.url(forResource: "httpTTS", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let defaults = try? JSONDecoder().decode([HttpTTS].self, from: data) {
            values = defaults
        }
        httpTTSEngines = values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if !appTTSEngine.isEmpty, selectedHTTPEngine == nil { appTTSEngine = "" }
    }
}

#if DEBUG
private struct ReaderFailureTestLoader: ChapterContentLoading {
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        .init(content: ProcessInfo.processInfo.arguments.contains("-uiReaderPartialFailure") ? "本章只加载了第一页正文。" : "",
              diagnostics: [.init(severity: .error, code: "content.request", message: "测试书源正文请求失败", rule: chapter.url)])
    }
}
#endif


/// 长按正文弹出的快速替换：选好要替换的文字和替换成的内容，保存为净化规则并立即生效。
private struct ReaderQuickReplaceSheet: View {
    let pick: ReaderTextPick
    let bookName: String
    let sourceURL: String
    let rulesDisabled: Bool
    let makeRule: () -> ReplaceRule
    let onSave: (ReplaceRule) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var pattern: String
    @State private var replacement = ""
    @State private var scope = 0
    @State private var isRegex = false
    @State private var saving = false
    @State private var error: String?

    init(pick: ReaderTextPick, bookName: String, sourceURL: String, rulesDisabled: Bool,
         makeRule: @escaping () -> ReplaceRule, onSave: @escaping (ReplaceRule) async -> String?) {
        self.pick = pick
        self.bookName = bookName
        self.sourceURL = sourceURL
        self.rulesDisabled = rulesDisabled
        self.makeRule = makeRule
        self.onSave = onSave
        _pattern = State(initialValue: pick.word)
    }

    private var trimmedPattern: String { pattern.trimmingCharacters(in: .newlines) }

    private var paragraphHeight: CGFloat {
        let lines = max(1, min(6, pick.paragraph.count / 18 + 1))
        return CGFloat(lines) * 22 + 12
    }

    private var matchCount: Int {
        guard !trimmedPattern.isEmpty else { return 0 }
        if isRegex {
            guard let regex = try? NSRegularExpression(pattern: trimmedPattern) else { return 0 }
            return regex.numberOfMatches(in: pick.paragraph, range: NSRange(location: 0, length: (pick.paragraph as NSString).length))
        }
        return pick.paragraph.components(separatedBy: trimmedPattern).count - 1
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    ReaderParagraphSelectView(text: pick.paragraph, selection: $pattern)
                        .frame(height: paragraphHeight)
                } header: {
                    Text("所在段落")
                } footer: {
                    Text("在段落里拖动选择要替换的文字，会自动填到下面。")
                }
                Section("替换") {
                    ReadingTextField("要替换的文字", text: $pattern, axis: .vertical)
                        .accessibilityIdentifier("quickReplace.pattern")
                    ReadingTextField("替换为（留空则删除）", text: $replacement, axis: .vertical)
                        .accessibilityIdentifier("quickReplace.replacement")
                    Toggle("使用正则表达式", isOn: $isRegex)
                    if !trimmedPattern.isEmpty {
                        Text(isRegex && (try? NSRegularExpression(pattern: trimmedPattern)) == nil
                             ? "正则表达式无效"
                             : "本段匹配 \(matchCount) 处")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Picker("作用范围", selection: $scope) {
                        Text("仅本书").tag(0)
                        Text("本书源").tag(1)
                        Text("全部书籍").tag(2)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("作用范围")
                } footer: {
                    Text(rulesDisabled
                         ? "本书已关闭净化规则，规则会保存，但要在阅读菜单里打开「替换规则」后才生效。"
                         : "保存后立即重排本章；之后可在「我的 → 净化规则」里修改或删除。")
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle("替换文字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(saving || trimmedPattern.isEmpty
                                  || (isRegex && (try? NSRegularExpression(pattern: trimmedPattern)) == nil))
                        .accessibilityIdentifier("quickReplace.save")
                }
            }
        }
        .readingPresentationDetents([.medium, .large])
    }

    private func save() {
        var rule = makeRule()
        let shown = trimmedPattern.count > 12 ? String(trimmedPattern.prefix(12)) + "…" : trimmedPattern
        rule.name = replacement.isEmpty ? "删除「\(shown)」" : "「\(shown)」→「\(replacement.prefix(12))」"
        rule.group = "阅读时添加"
        rule.pattern = trimmedPattern
        rule.replacement = replacement
        rule.isRegex = isRegex
        rule.scopeContent = true
        rule.scopeTitle = false
        rule.isEnabled = true
        switch scope {
        case 0: rule.scope = bookName.isEmpty ? nil : bookName
        case 1: rule.scope = sourceURL.isEmpty ? nil : sourceURL
        default: rule.scope = nil
        }
        saving = true
        error = nil
        Task {
            let failure = await onSave(rule)
            saving = false
            if let failure { error = failure } else { dismiss() }
        }
    }
}


/// 替换面板里可选字的段落：选中的文字实时填入「要替换的文字」。
private struct ReaderParagraphSelectView: UIViewRepresentable {
    let text: String
    @Binding var selection: String

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.font = UIFont.preferredFont(forTextStyle: .callout)
        view.adjustsFontForContentSizeCategory = true
        view.text = text
        view.delegate = context.coordinator
        view.accessibilityIdentifier = "quickReplace.paragraph"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.selection = $selection
        if view.text != text { view.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var selection: Binding<String>
        init(selection: Binding<String>) { self.selection = selection }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let range = textView.selectedRange
            guard range.length > 0, NSMaxRange(range) <= (textView.text as NSString).length else { return }
            let value = (textView.text as NSString).substring(with: range)
            if selection.wrappedValue != value { selection.wrappedValue = value }
        }
    }
}

// MARK: - 短剧 / 听书播放

extension ReaderViewModel {
    /// 本章正文只有一个音视频地址（番茄短剧、漫剧、听书模式）时返回它，阅读页改为播放器。
    var currentMediaURL: URL? {
        let raw = scrollChapters.first(where: { $0.id == currentIndex })?.content ?? content
        return Self.mediaURL(in: raw, bookType: book.typeFlags)
    }

    var isAudioBook: Bool { book.typeFlags & 32 != 0 }
    /// 短剧 / 视频模式（类型位 4）。
    var isVideoBook: Bool { book.typeFlags & 4 != 0 && book.typeFlags & 32 == 0 }

    /// 书源的事件回调脚本（ruleContent.callBackJs），去掉 @js: / <js> 包装。
    var sourceCallbackScript: String {
        var script = (source?.ruleContent?.callBackJs ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if script.lowercased().hasPrefix("@js:") { script = String(script.dropFirst(4)) }
        if script.lowercased().hasPrefix("<js>") {
            script = String(script.dropFirst(4))
            if let end = script.range(of: "</js>", options: [.caseInsensitive, .backwards]) {
                script = String(script[..<end.lowerBound])
            }
        }
        return script
    }

    var hasSourceCallback: Bool { !sourceCallbackScript.isEmpty }

    func sourceDefines(_ function: String) -> Bool {
        guard let source else { return false }
        let needle = "function " + function + "("
        return (source.jsLib ?? "").contains(needle) || (source.loginUrl ?? "").contains(needle)
    }

    /// 书源请求头里的 Referer / User-Agent 一并带给播放器，部分视频地址要校验。
    var mediaHeaders: [String: String] {
        guard let source, let headers = try? BookSourceHeaderResolver().resolve(source) else { return [:] }
        return headers.filter { ["referer", "user-agent", "cookie"].contains($0.key.lowercased()) }
    }

    nonisolated static func mediaURL(in raw: String, bookType: Int) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<"), let start = text.range(of: "http") {
            text = String(text[start.lowerBound...])
            if let end = text.firstIndex(where: { "\"'<> ".contains($0) }) { text = String(text[..<end]) }
        }
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        guard !text.isEmpty, !text.contains("\n"), !text.contains(" "),
              text.lowercased().hasPrefix("http") else { return nil }
        let lower = text.lowercased()
        let mediaExtensions = [".mp4", ".m3u8", ".mov", ".m4v", ".flv", ".mp3", ".m4a", ".aac", ".flac", ".wav", ".ogg"]
        let looksLikeMedia = mediaExtensions.contains { lower.contains($0) } || lower.contains("video") || lower.contains("audio")
        guard bookType & (4 | 32) != 0 || looksLikeMedia else { return nil }
        return URL(string: text)
    }
}

@MainActor
final class ReaderMediaPlayerHolder: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var isPlaying = false
    @Published private(set) var failure: String?
    private var currentURL: URL?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    var onEnd: (() -> Void)?

    init() {
        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] player, _ in
            let playing = player.rate > 0
            Task { @MainActor in self?.isPlaying = playing }
        }
    }

    func play(_ url: URL, headers: [String: String]) {
        guard url != currentURL else { return }
        currentURL = url
        failure = nil
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        var options: [String: Any] = [:]
        if !headers.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = headers }
        let item = AVPlayerItem(asset: AVURLAsset(url: url, options: options))
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onEnd?() }
        }
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let failed = item.status == .failed
            let message = item.error?.localizedDescription
            Task { @MainActor in if failed { self?.failure = message ?? "播放失败" } }
        }
        player.replaceCurrentItem(with: item)
        player.play()
    }

    func toggle() {
        if player.rate > 0 { player.pause() } else { player.play() }
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentURL = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }
}

struct ReaderMediaChapterView: View {
    let url: URL
    let headers: [String: String]
    let bookName: String
    let title: String
    let isAudio: Bool
    let chapters: [BookChapter]
    let currentIndex: Int
    let canGoPrevious: Bool
    let canGoNext: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onSelect: (Int) -> Void
    let onMenu: () -> Void
    @StateObject private var holder = ReaderMediaPlayerHolder()
    @AppStorage("readerMediaAutoNext") private var autoNext = true

    private var episodes: [(offset: Int, element: BookChapter)] {
        Array(chapters.enumerated()).filter { !$0.element.isVolume }
    }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if isAudio {
                        VStack(spacing: 16) {
                            Image(systemName: holder.isPlaying ? "waveform" : "headphones")
                                .font(.system(size: 54, weight: .light))
                                .foregroundStyle(.white.opacity(0.9))
                            Text(title).font(.headline).foregroundStyle(.white).lineLimit(2)
                            Button { holder.toggle() } label: {
                                Image(systemName: holder.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 56))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding()
                    } else {
                        VideoPlayer(player: holder.player)
                    }
                    if let failure = holder.failure {
                        Text("播放失败：\(failure)")
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                            .padding()
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                }
                .frame(height: isAudio ? proxy.size.height * 0.38 : proxy.size.height * 0.62)
                .clipped()

                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(bookName).font(.headline).lineLimit(1)
                            Text(title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Button(action: onMenu) {
                            Image(systemName: "ellipsis.circle").font(.title3)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("阅读菜单")
                    }
                    HStack(spacing: 10) {
                        mediaButton("上一集", systemImage: "backward.end.fill", enabled: canGoPrevious, action: onPrevious)
                        mediaButton(holder.isPlaying ? "暂停" : "播放", systemImage: holder.isPlaying ? "pause.fill" : "play.fill", enabled: true) { holder.toggle() }
                        mediaButton("下一集", systemImage: "forward.end.fill", enabled: canGoNext, action: onNext)
                    }
                    Toggle("自动播放下一集", isOn: $autoNext).font(.subheadline)
                    Text("选集 · 共 \(episodes.count) 集").font(.subheadline.weight(.semibold))
                    ScrollViewReader { reader in
                        ScrollView(showsIndicators: false) {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                                ForEach(episodes, id: \.offset) { item in
                                    let current = item.offset == currentIndex
                                    Button { onSelect(item.offset) } label: {
                                        Text(episodeLabel(item.element.title, fallback: item.offset + 1))
                                            .font(.footnote.weight(current ? .semibold : .regular))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.7)
                                            .frame(maxWidth: .infinity, minHeight: 38)
                                            .foregroundStyle(current ? Color.white : Color.primary)
                                            .background(current ? Color.accentColor : Color.secondary.opacity(0.12),
                                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                    .id(item.offset)
                                }
                            }
                            .padding(.bottom, 24)
                        }
                        .onAppear { reader.scrollTo(currentIndex, anchor: .center) }
                        .onChange(of: currentIndex) { value in
                            withAnimation { reader.scrollTo(value, anchor: .center) }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Color(uiColor: .systemBackground))
            }
        }
        .onAppear {
            holder.onEnd = { if autoNext && canGoNext { onNext() } }
            holder.play(url, headers: headers)
        }
        .onChange(of: url) { value in
            holder.onEnd = { if autoNext && canGoNext { onNext() } }
            holder.play(value, headers: headers)
        }
        .onDisappear { holder.stop() }
    }

    private func episodeLabel(_ title: String, fallback: Int) -> String {
        let digits = title.filter(\.isNumber)
        if !digits.isEmpty, title.count <= 8 { return digits }
        return title.isEmpty ? "\(fallback)" : title
    }

    private func mediaButton(_ title: String, systemImage: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
}


/// 外观主题「阅读半屏卡片跟随外观」：阅读页弹出的半屏面板铺主题页面背景（颜色 / 渐变 / 背景图），
/// 列表行用主题卡片底。关闭时保持原来的系统样式。
private struct ReaderPanelAppearanceModifier: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .readingScrollContentBackgroundHidden()
                .background { AppThemeCanvas().ignoresSafeArea() }
        } else {
            content
        }
    }
}

extension View {
    func readerPanelAppearance(_ enabled: Bool) -> some View {
        modifier(ReaderPanelAppearanceModifier(enabled: enabled))
    }
}


/// 阅读页「缓存」面板：从当前章 / 第一章开始，缓存 50 章 / 100 章 / 剩余全部；显示进度，可暂停、继续、重试失败章节。
/// 下载用书架同一个缓存中心（BookshelfCacheCenter），关掉面板、离开阅读页也会继续。
struct ReaderCacheSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var center = BookshelfCacheCenter.shared
    let book: Book
    let source: BookSource
    let chapters: [BookChapter]
    let currentIndex: Int
    @State private var start: ChapterCacheRequest.Start = .currentChapter
    @State private var count: ChapterCacheRequest.Count = .chapters(50)

    private var progress: BookshelfCacheCenter.Progress? { center.progress[book.bookUrl] }
    private var isCaching: Bool { progress?.isCaching == true }
    private var request: ChapterCacheRequest { .init(start: start, count: count) }

    private var plannedRange: (count: Int, first: String?, last: String?) {
        let jobs = request.jobs(chapters: chapters, currentIndex: currentIndex)
        return (jobs.count, jobs.first?.chapter.title, jobs.last?.chapter.title)
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section("从哪里开始") {
                    Picker("起点", selection: $start) {
                        Text("从当前章").tag(ChapterCacheRequest.Start.currentChapter)
                        Text("从第一章").tag(ChapterCacheRequest.Start.firstChapter)
                    }
                    .pickerStyle(.segmented)
                }
                .readingRowBackground()
                Section {
                    Picker("章数", selection: $count) {
                        Text("50 章").tag(ChapterCacheRequest.Count.chapters(50))
                        Text("100 章").tag(ChapterCacheRequest.Count.chapters(100))
                        Text("剩余全部").tag(ChapterCacheRequest.Count.allRemaining)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("缓存多少章")
                } footer: {
                    let range = plannedRange
                    if range.count > 0, let first = range.first, let last = range.last {
                        Text("将缓存 \(range.count) 章：\(first) — \(last)。已缓存的章节会直接跳过。")
                    } else {
                        Text("没有可缓存的章节。")
                    }
                }
                .readingRowBackground()
                if let progress, progress.total > 0 || progress.isPaused {
                    Section("进度") {
                        ProgressView(value: Double(progress.completed), total: Double(max(progress.total, 1)))
                            .tint(ReadingTheme.accent)
                        HStack {
                            Text(progress.isCaching ? "正在缓存" : (progress.isPaused ? "已暂停" : "缓存完成"))
                            Spacer()
                            Text("\(progress.completed) / \(progress.total)").monospacedDigit().foregroundStyle(.secondary)
                        }
                        if progress.failed > 0 {
                            Text("\(progress.failed) 章没有取到").foregroundStyle(.orange)
                        }
                        if progress.isCaching {
                            Button("暂停", systemImage: "pause.circle") { center.pause(book.bookUrl) }
                                .accessibilityIdentifier("reader.cache.pause")
                        } else if progress.isPaused, center.canResume(book.bookUrl) {
                            Button("继续", systemImage: "play.circle") { center.resume(book.bookUrl) }
                                .accessibilityIdentifier("reader.cache.resume")
                        }
                        if !progress.isCaching, progress.failed > 0, center.canResume(book.bookUrl) {
                            Button("重试失败章节（\(progress.failed)）", systemImage: "arrow.clockwise") {
                                center.retryFailed(book.bookUrl)
                            }
                            .accessibilityIdentifier("reader.cache.retry")
                        }
                    }
                    .readingRowBackground()
                }
                Section {
                    Button {
                        center.start(book: book, source: source, chapters: chapters, request: request, currentIndex: currentIndex)
                    } label: {
                        Label(isCaching ? "正在缓存…" : "开始缓存", systemImage: "arrow.down.circle")
                    }
                    .disabled(isCaching || plannedRange.count == 0)
                    .accessibilityIdentifier("reader.cache.start")
                } footer: {
                    Text("关掉面板或离开阅读页后会在后台继续；目录里的已缓存标记会跟着更新。")
                }
                .readingRowBackground()
            }
            .readingThemedListBackground()
            .navigationTitle("缓存章节")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
    }
}

/// 阅读页里和书源有关的面板。
enum ReaderSourceSheet: Identifiable {
    case login(BookSource)
    case sourceVariable(BookSource)
    case bookVariable
    case detail
    case debug(SourceDebugContentTarget, BookSource)
    case web(URL, BookSource)

    var id: String {
        switch self {
        case .login(let source): "login:\(source.id)"
        case .sourceVariable(let source): "sourceVariable:\(source.id)"
        case .bookVariable: "bookVariable"
        case .detail: "detail"
        case .debug(let target, _): "debug:\(target.chapter.url)"
        case .web(let url, _): "web:\(url.absoluteString)"
        }
    }
}

/// 书籍操作卡片里的一个操作。
struct ReaderBookActionItem: Identifiable {
    let icon: String
    let title: String
    var enabled: Bool = true
    let action: () -> Void
    var id: String { title }

    init(_ icon: String, _ title: String, enabled: Bool = true, action: @escaping () -> Void) {
        self.icon = icon
        self.title = title
        self.enabled = enabled
        self.action = action
    }
}

/// 不用 LazyVGrid 的等宽网格：所有格子和卡片一起出现、一起消失。
struct ReaderBookActionGrid<Cell: View>: View {
    let items: [ReaderBookActionItem]
    let columns: Int
    @ViewBuilder let cell: (ReaderBookActionItem) -> Cell

    var body: some View {
        let rows = stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
        VStack(spacing: 12) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: 4) {
                    ForEach(rows[index]) { item in cell(item) }
                    // 补位格子固定高度：之前用 minHeight 的 Color.clear 会把剩余高度全吃掉，
                    // 卡片被撑满整屏、最后一行沉到底部（中间一大片空白）。
                    ForEach(0..<(columns - rows[index].count), id: \.self) { _ in
                        Color.clear.frame(maxWidth: .infinity).frame(height: 58)
                    }
                }
            }
        }
    }
}

// MARK: - 漫画模式

/// 漫画一页图片：地址 + 这张图要带的请求头。
struct ReaderComicImage: Identifiable, Hashable {
    let id: Int
    let url: URL
}

extension ReaderViewModel {
    var isComicBook: Bool { book.typeFlags & 64 != 0 }

    /// 本章原始正文（连续滚动时取当前章节那一段）。
    var currentRawContent: String {
        scrollChapters.first(where: { $0.id == currentIndex })?.content ?? content
    }

    /// 本章里的漫画图片：<img src="…"> 标签（去掉段评气泡），以及单独一行的图片地址。
    /// 结果按正文缓存：阅读页每次刷新（菜单、进度、电量）不再重新解析整章。
    var currentComicImages: [ReaderComicImage] {
        let raw = currentRawContent
        if let cached = ReaderComicImageParseCache.shared.value(for: raw) { return cached }
        let images = Self.comicImageURLs(in: raw).enumerated().map { ReaderComicImage(id: $0.offset, url: $0.element) }
        ReaderComicImageParseCache.shared.store(images, for: raw)
        return images
    }

    static func comicImageURLs(in raw: String) -> [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL?) {
            guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  seen.insert(url.absoluteString).inserted else { return }
            urls.append(url)
        }
        if let expression = ReaderInlineMarkup.tagExpression {
            let range = NSRange(raw.startIndex..., in: raw)
            for match in expression.matches(in: raw, range: range) {
                guard match.numberOfRanges > 1, let srcRange = Range(match.range(at: 1), in: raw) else { continue }
                if case .image(let url) = ReaderInlineMarkup.parse(src: String(raw[srcRange])) { add(url) }
            }
        }
        // 部分书源正文直接是一行一个图片地址。
        let imageExtensions = [".jpg", ".jpeg", ".png", ".webp", ".gif", ".bmp", ".avif", ".heic"]
        for line in raw.split(whereSeparator: \.isNewline) {
            var text = line.trimmingCharacters(in: .whitespaces)
            guard text.lowercased().hasPrefix("http"), !text.contains(" "), !text.contains("<") else { continue }
            if let comma = text.range(of: ",{") { text = String(text[..<comma.lowerBound]) }
            let lower = text.lowercased()
            guard imageExtensions.contains(where: { lower.contains($0) }) || lower.contains("image") || lower.contains("/img") else { continue }
            add(URL(string: text.replacingOccurrences(of: "&amp;", with: "&")))
        }
        return urls
    }
}

@MainActor
final class ReaderComicImageParseCache {
    static let shared = ReaderComicImageParseCache()
    private var key: Int?
    private var length = -1
    private var images: [ReaderComicImage] = []

    func value(for raw: String) -> [ReaderComicImage]? {
        let utf16 = raw.utf16.count
        guard utf16 == length, key == raw.hashValue else { return nil }
        return images
    }

    func store(_ images: [ReaderComicImage], for raw: String) {
        key = raw.hashValue
        length = raw.utf16.count
        self.images = images
    }
}

/// 漫画图片加载（带书源的 Referer / UA / Cookie，很多图床要校验）。
@MainActor
final class ReaderComicImageLoader: ObservableObject {
    static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.totalCostLimit = 160 * 1024 * 1024
        return cache
    }()

    @Published private(set) var image: UIImage?
    @Published private(set) var failed = false
    private var task: Task<Void, Never>?

    func load(_ url: URL, headers: [String: String]) {
        if let cached = Self.cache.object(forKey: url as NSURL) {
            image = cached
            return
        }
        task?.cancel()
        failed = false
        task = Task { [weak self] in
            var request = URLRequest(url: url, timeoutInterval: 30)
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
                guard let decoded = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                let prepared = await decoded.byPreparingForDisplay() ?? decoded
                Self.cache.setObject(prepared, forKey: url as NSURL, cost: data.count)
                guard !Task.isCancelled else { return }
                self?.image = prepared
            } catch {
                guard !Task.isCancelled else { return }
                self?.failed = true
            }
        }
    }

    func cancel() { task?.cancel() }
}

private struct ReaderComicPageView: View {
    let image: ReaderComicImage
    let headers: [String: String]
    let width: CGFloat
    @StateObject private var loader = ReaderComicImageLoader()

    var body: some View {
        Group {
            if let uiImage = loader.image {
                Image(uiImage: uiImage)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(uiImage.size, contentMode: .fit)
                    .frame(width: width)
            } else if loader.failed {
                Button { loader.load(image.url, headers: headers) } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark").font(.title2)
                        Text("第 \(image.id + 1) 页加载失败，点按重试").font(.footnote)
                    }
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: width, height: width * 0.8)
                }
                .buttonStyle(.plain)
            } else {
                ProgressView()
                    .tint(.white)
                    .frame(width: width, height: width * 1.3)
                    .overlay(alignment: .bottom) {
                        Text("\(image.id + 1)").font(.caption2).foregroundStyle(.white.opacity(0.35)).padding(.bottom, 12)
                    }
            }
        }
        .onAppear { loader.load(image.url, headers: headers) }
    }
}

/// 漫画模式阅读：黑底、图片铺满宽度上下连续滚动；轻点呼出阅读菜单；章节末尾切下一章。
struct ReaderComicChapterView: View {
    let images: [ReaderComicImage]
    let headers: [String: String]
    let title: String
    let chapterKey: Int
    let isLoading: Bool
    let loaded: Bool
    let errorText: String?
    let canGoPrevious: Bool
    let canGoNext: Bool
    let canChangeSource: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onRetry: () -> Void
    let onChangeSource: () -> Void
    let onReadAsText: () -> Void
    let onMenu: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if images.isEmpty {
                if isLoading || !loaded {
                    VStack(spacing: 14) {
                        ProgressView().tint(.orange).controlSize(.large)
                        Text("正在加载…").font(.subheadline).foregroundStyle(.white.opacity(0.7))
                    }
                } else {
                    ReaderModeUnavailableView(
                        title: "加载失败",
                        message: errorText ?? "未能解析到图片",
                        canChangeSource: canChangeSource,
                        alternativeTitle: "按文本阅读",
                        onRetry: onRetry,
                        onChangeSource: onChangeSource,
                        onAlternative: onReadAsText
                    )
                }
            } else {
                GeometryReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 0) {
                            if canGoPrevious {
                                chapterButton("上一章", icon: "chevron.up", action: onPrevious)
                            }
                            Text(title)
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)
                                .padding(.vertical, 10)
                            ForEach(images) { image in
                                ReaderComicPageView(image: image, headers: headers, width: proxy.size.width)
                            }
                            if canGoNext {
                                chapterButton("下一章", icon: "chevron.down", action: onNext)
                            } else {
                                Text("已经是最后一章").font(.footnote).foregroundStyle(.white.opacity(0.45)).padding(.vertical, 28)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { onMenu() }
                    }
                    .id(chapterKey)
                }
                .ignoresSafeArea(edges: .bottom)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func chapterButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
        }
        .buttonStyle(.plain)
    }
}

/// 当前模式（漫画 / 音频）在这本书里取不到内容时的提示（参考应用）：重试、换源，或换回文本阅读。
struct ReaderModeUnavailableView: View {
    let title: String
    let message: String
    let canChangeSource: Bool
    let alternativeTitle: String
    let onRetry: () -> Void
    let onChangeSource: () -> Void
    let onAlternative: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 46))
                .foregroundStyle(.orange)
            Text(title).font(.title3.weight(.semibold)).foregroundStyle(.white)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .lineLimit(3)
            VStack(spacing: 10) {
                Button(action: onRetry) {
                    Label("重试", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                if canChangeSource {
                    Button(action: onChangeSource) {
                        Label("换源", systemImage: "arrow.triangle.2.circlepath")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                Button(action: onAlternative) {
                    Text(alternativeTitle)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.vertical, 6)
                }
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .frame(maxWidth: 320)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }
}

private struct ReaderDefersSystemGesturesModifier: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.defersSystemGestures(on: enabled ? .all : [])
        } else {
            content
        }
    }
}

extension View {
    /// 编辑页眉页脚时，屏幕边缘的系统手势先让给组件拖动（iOS 16 起）。
    func readerDefersSystemGestures(_ enabled: Bool) -> some View {
        modifier(ReaderDefersSystemGesturesModifier(enabled: enabled))
    }
}


/// 过一会儿才淡入的内容：加载很快时不出现，避免打开时一闪一闪。
struct ReaderDelayedAppear<Content: View>: View {
    let delay: Double
    @ViewBuilder let content: () -> Content
    @State private var visible = false

    var body: some View {
        content()
            .opacity(visible ? 1 : 0)
            .task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                withAnimation(.easeIn(duration: 0.2)) { visible = true }
            }
    }
}

struct ReaderPreviewImage: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}


/// 原书排版朗读的状态：读的是哪个 spine 文件、每段在引擎文字里的范围。
final class EPUBSpeechSession {
    struct Paragraph {
        var text: String
        var range: NSRange
    }

    var spine = 0
    var paragraphs: [Paragraph] = []
    var currentIndex = 0
    /// 换声音 / 换章重新开始时先停再读：这段时间不清除高亮。
    var pendingRestart = false
}


/// 把「阅读页第一页能看了」告诉开书动画（只置位，不清零：清零由开书时做）。
private struct ReaderOpenReadyProbe: View {
    let ready: Bool

    var body: some View {
        Color.clear
            .onAppear { if ready { ReaderOpenSignal.ready = true } }
            .onChange(of: ready) { if $0 { ReaderOpenSignal.ready = true } }
    }
}

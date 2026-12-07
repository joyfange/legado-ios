import SwiftUI
import UIKit
import XCTest
@testable import Legado

/// 打开书籍的回归测试：在真实窗口里挂上完整的阅读页（ReaderView），分别用默认设置、
/// 旧版本留下的设置（旧主题 id、缺字段 / 损坏的存档）以及开启正则高亮（含渐变、圆角、波浪线规则），
/// 在翻页模式和滚动模式下打开同一本书，并把正文真正画一遍。任何一步闪退都会让整个测试进程失败。

/// 主线程栈峰值测量：先把当前栈指针以下没用到的部分填上固定字节，打开阅读页后看被覆盖到多深。
/// 真机主线程栈只有约 1MB（模拟器约 8MB），模拟器不闪退不代表真机不会栈溢出。
enum MainStackProbe {
    static let pattern: UInt64 = 0xA5A5_A5A5_A5A5_A5A5
    @inline(never) static func paint() {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let size = UInt(pthread_get_stacksize_np(thread))
        var marker: UInt8 = 0
        let sp = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        let bottom = top - size + 32 * 1024
        let end = (sp - 8 * 1024) & ~UInt(7)
        guard end > bottom else { return }
        let start = UnsafeMutablePointer<UInt64>(bitPattern: bottom)!
        start.initialize(repeating: pattern, count: Int((end - bottom) / 8))
    }

    /// 栈从顶部往下用了多少字节（峰值）。
    static func peakUsage() -> Int {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let size = UInt(pthread_get_stacksize_np(thread))
        var address = top - size + 32 * 1024
        while address < top, UnsafePointer<UInt64>(bitPattern: address)!.pointee == pattern { address += 8 }
        return Int(top - address)
    }
}

@MainActor
final class ReaderOpenBookTests: XCTestCase {
    /// 测试会改动的设置键：测试前记下原值，测试后原样恢复。
    private static let touchedKeys = [
        "pageAnim", "readerPageAnimation", "readerTheme", "readerPreviousDayTheme", "readerDarkTheme",
        "readerFollowSystemDark", "readerUseBackgroundImage", "readerCustomBackgroundHex", "readerCustomForegroundHex",
        "readerCustomDarkBackgroundHex", "readerCustomDarkForegroundHex", "readerCustomUseImage", "readerCustomDarkUseImage",
        "textFont", "textSize", "textBold", "paragraphIndent", "readerParagraphBlankLines", "readerTextCenter",
        "readerTipCustomFont", "titleColorHex", "themeMode", "showsReviewBubbles",
        ReaderHighlightStore.storageKey, ReaderThemeStore.storageKey,
        "chineseConverterType", "readerBrightness", "readerHideStatusBar", "readerHideHomeIndicator",
        "readerKeepScreenOn", "screenOrientation", "underlineMode", "ttsHighlightEnabled", "readAloudByPage",
        "readerPresetOverrides", "readerUserThemes", "readerHiddenThemes"
    ]
    static let dialogueText = """
    “你回来了？”她站在门口，声音很轻。<img src="dp:5">
    ‘先别说话。’他把伞收起来，「外面还在下雨」，『灯塔第三次亮了』。
    【提示】潮水会在天亮前退去。“这一句没有结束引号，跨页补偿会高亮到段尾
    雨落在旧城的瓦檐上，细密得像一封迟到了许多年的信。林深推开阁楼的窗，远处的灯塔正越过雾气。
    """

    /// 记下设置和正则高亮规则，返回恢复用的闭包（测试结束时调用）。
    private func preserveSettings() -> () -> Void {
        let defaults = UserDefaults.standard
        var saved: [String: Any] = [:]
        for key in Self.touchedKeys { saved[key] = defaults.object(forKey: key) }
        let store = ReaderHighlightStore.shared
        let enabled = store.enabled, rules = store.rules
        return {
            for key in Self.touchedKeys {
                if let value = saved[key] { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            store.restoreForTesting(enabled: enabled, rules: rules)
        }
    }

    // MARK: - 打开书籍

    func testOpenBookWithDefaultSettingsInPagedAndScrollMode() async throws {
        let restore = preserveSettings()
        defer { restore() }
        resetReaderSettings()
        ReaderHighlightStore.shared.restoreForTesting(enabled: true, rules: ReaderHighlightRule.builtIns)
        for mode in [0, 1, 2, 4, 3] {
            try await openBook(pageAnimation: mode)
        }
    }

    func testOpenBookWithLegacyPersistedSettings() async throws {
        let restore = preserveSettings()
        defer { restore() }
        resetReaderSettings()
        let defaults = UserDefaults.standard
        // 旧版本只存了 readerPageAnimation；主题 id 是旧的 "dark"；各种值超出现在的范围或已不存在。
        defaults.removeObject(forKey: "pageAnim")
        defaults.set(1, forKey: "readerPageAnimation")
        defaults.set("dark", forKey: "readerTheme")
        defaults.set("night", forKey: "readerPreviousDayTheme")
        defaults.set("removed-theme", forKey: "readerDarkTheme")
        defaults.set(true, forKey: "readerFollowSystemDark")
        defaults.set(true, forKey: "readerUseBackgroundImage")
        defaults.set("not-a-colour", forKey: "readerCustomBackgroundHex")
        defaults.set("#12", forKey: "readerCustomForegroundHex")
        defaults.set("/nonexistent/font.ttf", forKey: "textFont")
        defaults.set(9, forKey: "readerParagraphBlankLines")
        defaults.set(true, forKey: "readerTipCustomFont")
        defaults.set("zzzzzz", forKey: "titleColorHex")
        // 旧 / 损坏的存档：解码失败时必须回到默认值。
        defaults.set(Data("{\"version\":1,\"rules\":[{\"id\":\"builtin.double\"}]".utf8), forKey: ReaderHighlightStore.storageKey)
        defaults.set(Data("[{\"name\":1}]".utf8), forKey: ReaderThemeStore.storageKey)
        try await openBook(pageAnimation: nil)
        defaults.set("night", forKey: "readerTheme")
        defaults.set(3, forKey: "pageAnim")
        try await openBook(pageAnimation: nil)
        defaults.set(ReaderStylePreset.customID, forKey: "readerTheme")
        defaults.set(0, forKey: "pageAnim")
        try await openBook(pageAnimation: nil)
    }

    func testOpenBookWithRegexHighlightRulesInPagedAndScrollModeLightAndDark() async throws {
        let restore = preserveSettings()
        defer { restore() }
        resetReaderSettings()
        var rules = ReaderHighlightRule.builtIns.map { rule -> ReaderHighlightRule in
            var value = rule
            value.enabled = true
            return value
        }
        rules[0].lightCSS = ReaderHighlightCSSPreset.all[1].light
        rules[0].darkCSS = ReaderHighlightCSSPreset.all[1].dark
        rules[1].lightCSS = "color: currentColor; background: #FFD70080; border-radius: 999px; text-decoration: underline wavy #f00;"
        rules[2].lightCSS = "text-decoration: line-through double rgba(0,0,0,.5); background-color: rgb(255 0 0 / 30%);"
        rules[2].fontName = "rounded"
        rules[2].fontSize = 26
        rules[2].fontWeight = 7
        var custom = ReaderHighlightRule(id: "custom.test", name: "测试", pattern: "灯塔", lightColor: "E5483D", darkColor: "FF6961")
        custom.lightCSS = "color: linear-gradient(90deg, #f00, #00f); background: linear-gradient(to right, #fff8, transparent); text-decoration: line-through wavy;"
        custom.paddingHorizontal = 3
        custom.paddingVertical = 2
        custom.fontName = "/missing-font.ttf"
        var broken = ReaderHighlightRule(id: "custom.broken", name: "无效正则", pattern: "([未闭合")
        broken.lightCSS = "color: ;;; background: url(x); border-radius: abc"
        rules += [custom, broken]
        ReaderHighlightStore.shared.restoreForTesting(enabled: true, rules: rules)
        for theme in ["wechat", "night"] {
            UserDefaults.standard.set(theme, forKey: "readerTheme")
            for mode in [0, 3] {
                try await openBook(pageAnimation: mode, expectHighlight: true)
            }
        }
    }

    /// 自定义浅色 / 深色主题、跟随系统深色模式，以及各种段评气泡样式下打开书籍。
    func testOpenBookWithCustomThemesAndBubbleStyles() async throws {
        let restore = preserveSettings()
        defer { restore() }
        resetReaderSettings()
        let defaults = UserDefaults.standard
        defaults.set("123456", forKey: ReaderStylePreset.customDarkBackgroundKey)
        defaults.set("EEDDCC", forKey: ReaderStylePreset.customDarkForegroundKey)
        defaults.set(true, forKey: ReaderCustomThemeImage.darkUseKey)
        defaults.set(ReaderStylePreset.customDarkID, forKey: "readerTheme")
        defaults.set(ReaderStylePreset.customDarkID, forKey: "readerDarkTheme")
        defaults.set(ReaderStylePreset.customID, forKey: "readerPreviousDayTheme")
        defaults.set(true, forKey: "readerFollowSystemDark")
        let store = BubbleStyleStore.shared
        let previousSelection = store.selectedID, previousNumberScale = store.numberScale, previousPreferSource = store.preferSource
        var svgStyle = BubbleStyle()
        svgStyle.name = "测试 SVG 气泡"
        svgStyle.mode = "svg"
        svgStyle.svg = BubbleTemplate.square.svg
        svgStyle.followText = false
        try store.save(svgStyle)
        defer {
            try? store.delete(svgStyle.id)
            try? store.select(previousSelection)
            try? store.setNumberScale(previousNumberScale)
            try? store.setPreferSource(previousPreferSource)
        }
        try store.setNumberScale(0.7)
        try store.setPreferSource(true)
        for selection in ["builtin.bubble", "builtin.square", "builtin.candy", svgStyle.id] {
            try store.select(selection)
            try await openBook(pageAnimation: 0)
        }
        try await openBook(pageAnimation: 3)
        defaults.set("2", forKey: "themeMode")
        try await openBook(pageAnimation: 0)
    }

    /// 阅读设置「显示 / 朗读」新加的各项（简繁转换、亮度、状态栏、屏幕方向、底线、朗读高亮）
    /// 以及主题库（预设改色、自建主题）全部改成非默认值后打开书籍。
    func testOpenBookWithDisplaySpeechAndThemeLibrarySettings() async throws {
        let restore = preserveSettings()
        defer { restore() }
        resetReaderSettings()
        let defaults = UserDefaults.standard
        defaults.set(0.6, forKey: "readerBrightness")
        defaults.set(true, forKey: "readerHideStatusBar")
        defaults.set(true, forKey: "readerHideHomeIndicator")
        defaults.set(true, forKey: "readerKeepScreenOn")
        defaults.set(1, forKey: "underlineMode")
        defaults.set(true, forKey: "ttsHighlightEnabled")
        ReaderThemeLibrary.update("wechat", background: "334455", foreground: "EEEEEE")
        let themeID = ReaderThemeLibrary.newUserThemeID()
        ReaderThemeLibrary.saveUserTheme(ReaderThemeLibrary.UserTheme(id: themeID, name: "测试深色", dark: true,
                                                                       backgroundHex: "101010", foregroundHex: "DDDDDD"))
        for orientation in ["0", "1", "2", "3", "4", "5"] {
            defaults.set(orientation, forKey: "screenOrientation")
            try await openBook(pageAnimation: 0)
        }
        for converter in [1, 2] {
            defaults.set(converter, forKey: "chineseConverterType")
            for mode in [0, 3] { try await openBook(pageAnimation: mode) }
        }
        defaults.set(themeID, forKey: "readerTheme")
        try await openBook(pageAnimation: 0)
        defaults.set("wechat", forKey: "readerTheme")
        try await openBook(pageAnimation: 3)
    }

    /// 走真实的打开流程（不是演示书）：本地 TXT 书读目录 → ReaderView(book:chapters:) 读正文、套替换规则、存进度。
    func testOpenRealLocalTXTBookWithUserLikeSettings() async throws {
        let restore = preserveSettings()
        defer { restore() }
        resetReaderSettings()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("open-book-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("测试书.txt")
        var text = ""
        for index in 1...6 {
            text += "第\(index)章 灯塔\n\n" + String(repeating: Self.dialogueText + "\n", count: 8) + "\n"
        }
        try text.write(to: file, atomically: true, encoding: .utf8)
        let book = Book(bookUrl: file.absoluteString, name: "测试书", origin: "local")
        let chapters = try LocalBookService().loadChapters(book: book).chapters
        XCTAssertFalse(chapters.isEmpty)
        let defaults = UserDefaults.standard
        for (converter, brightness, mode) in [(0, 0.0, 0), (2, 0.5, 0), (1, 0.7, 3), (0, 0.0, 1)] {
            defaults.set(converter, forKey: "chineseConverterType")
            defaults.set(brightness, forKey: "readerBrightness")
            defaults.set(mode, forKey: "pageAnim")
            try await openReader(ReaderView(book: book, chapters: chapters, initialIndex: 1), mode: mode)
        }
    }

    private func openReader(_ readerView: ReaderView, mode: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        let reader = readerView
            .environmentObject(BookLibraryModel.demo(books: DemoContent.books))
            .environmentObject(SourceLibraryModel.demo(sources: DemoContent.sources))
            .environmentObject(ReplaceRuleLibraryModel.demo())
            .environmentObject(ReadingActivityModel.demo())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window.windowScene = scene
        }
        MainStackProbe.paint()
        let host = UIHostingController(rootView: ReadingNavigationStack { reader })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            let peak = MainStackProbe.peakUsage()
            print("MAIN-STACK-PEAK \(peak / 1024) KB (本地书 翻页 \(mode))")
        }
        var ready = false
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 100_000_000)
            host.view.layoutIfNeeded()
            if mode == 3 {
                if let scroll = Self.find(ReaderScrollCollectionView.self, in: host.view), !scroll.visibleCells.isEmpty { ready = true; break }
            } else if let text = Self.find(ReaderLayoutTextView.self, in: host.view), text.textStorage.length > 0 {
                ready = true; break
            }
        }
        XCTAssertTrue(ready, "真实书籍的正文没有出现（翻页模式 \(mode)）", file: file, line: line)
        print("MAIN-STACK-BEFORE-DRAW \(MainStackProbe.peakUsage() / 1024) KB (本地书 翻页 \(mode))")
        _ = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }

    /// 阅读页的正文视图必须一开始就用正则高亮的排版器（不能事后替换系统文本视图的排版器）。
    /// 对照：一个最简单的页面用多少主线程栈，用来判断阅读页的数字是否异常。
    func testMainStackBaseline() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window.windowScene = scene
        }
        MainStackProbe.paint()
        let host = UIHostingController(rootView: ReadingNavigationStack { Text("对照") })
        window.rootViewController = host
        window.makeKeyAndVisible()
        for _ in 0..<5 { try await Task.sleep(nanoseconds: 100_000_000); host.view.layoutIfNeeded() }
        print("MAIN-STACK-BASE \(MainStackProbe.peakUsage() / 1024) KB (简单页 未截图)")
        MainStackProbe.paint()
        _ = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        print("MAIN-STACK-BASE \(MainStackProbe.peakUsage() / 1024) KB (简单页 截图)")
        MainStackProbe.paint()
        try await Task.sleep(nanoseconds: 300_000_000)
        print("MAIN-STACK-BASE \(MainStackProbe.peakUsage() / 1024) KB (空闲)")
        window.isHidden = true
        window.rootViewController = nil
    }

    func testPagedTextViewIsBuiltWithHighlightLayoutManager() {
        let view = ReaderLayoutTextView.makeTextKit1()
        XCTAssertTrue(view.layoutManager is ReaderHighlightLayoutManager)
        XCTAssertTrue(view.textContainer.layoutManager === view.layoutManager)
        XCTAssertNotNil(view.layoutManager.textStorage)
        XCTAssertTrue(view.textStorage === view.layoutManager.textStorage)
        let text = NSMutableAttributedString(string: Self.dialogueText, attributes: [.font: UIFont.systemFont(ofSize: 18), .foregroundColor: UIColor.black])
        ReaderHighlighter.apply(rules: ReaderHighlightRule.builtIns, to: text, in: NSRange(location: 0, length: text.length), foreground: .black, dark: false)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        view.attributedText = text
        view.layoutManager.ensureLayout(for: view.textContainer)
        XCTAssertGreaterThan(view.layoutManager.numberOfGlyphs, 0)
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { context in view.layer.render(in: context.cgContext) }
        XCTAssertGreaterThan(image.size.width, 0)
    }

    // MARK: - 辅助

    private func resetReaderSettings() {
        let defaults = UserDefaults.standard
        for key in Self.touchedKeys where key != ReaderHighlightStore.storageKey && key != ReaderThemeStore.storageKey {
            defaults.removeObject(forKey: key)
        }
        defaults.set(false, forKey: "readerUseBackgroundImage")
    }

    private func openBook(pageAnimation: Int?, expectHighlight: Bool = false,
                          file: StaticString = #filePath, line: UInt = #line) async throws {
        if let pageAnimation { UserDefaults.standard.set(pageAnimation, forKey: "pageAnim") }
        let book = DemoContent.books[0]
        let reader = ReaderView(demoBook: book, chapters: DemoContent.readerChapters, initialIndex: 0,
                                content: Self.dialogueText + DemoContent.readerText)
            .environmentObject(BookLibraryModel.demo(books: DemoContent.books))
            .environmentObject(SourceLibraryModel.demo(sources: DemoContent.sources))
            .environmentObject(ReplaceRuleLibraryModel.demo())
            .environmentObject(ReadingActivityModel.demo())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window.windowScene = scene
        }
        MainStackProbe.paint()
        let host = UIHostingController(rootView: ReadingNavigationStack { reader })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            let peak = MainStackProbe.peakUsage()
            print("MAIN-STACK-PEAK \(peak / 1024) KB (演示书 翻页 \(pageAnimation ?? -1))")
        }
        let mode = pageAnimation ?? UserDefaults.standard.integer(forKey: "pageAnim")
        for _ in 0..<40 {
            try await Task.sleep(nanoseconds: 100_000_000)
            host.view.layoutIfNeeded()
            if mode == 3 {
                if let scroll = Self.find(ReaderScrollCollectionView.self, in: host.view), !scroll.visibleCells.isEmpty { break }
            } else if let text = Self.find(ReaderLayoutTextView.self, in: host.view), text.textStorage.length > 0 {
                break
            }
        }
        let found = mode == 3 ? Self.find(ReaderScrollCollectionView.self, in: host.view) != nil
            : Self.find(ReaderLayoutTextView.self, in: host.view) != nil
        XCTAssertTrue(found, "阅读页正文没有出现（翻页模式 \(mode)）", file: file, line: line)
        // 把整个阅读页画一遍：高亮背景、渐变文字、波浪线都走自绘排版器。
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        XCTAssertGreaterThan(image.size.height, 0, file: file, line: line)
        if mode != 3, let text = Self.find(ReaderLayoutTextView.self, in: host.view) {
            XCTAssertTrue(text.layoutManager is ReaderHighlightLayoutManager, file: file, line: line)
            XCTAssertTrue(text.textContainer.layoutManager === text.layoutManager, file: file, line: line)
            _ = UIGraphicsImageRenderer(bounds: text.bounds).image { context in text.layer.render(in: context.cgContext) }
            if expectHighlight {
                var highlighted = false
                text.textStorage.enumerateAttribute(.readerHighlight, in: NSRange(location: 0, length: text.textStorage.length)) { value, _, stop in
                    if value != nil { highlighted = true; stop.pointee = true }
                }
                XCTAssertTrue(highlighted, "正则高亮没有作用到正文（翻页模式 \(mode)）", file: file, line: line)
            }
        }
        if mode == 3, let scroll = Self.find(ReaderScrollCollectionView.self, in: host.view) {
            _ = UIGraphicsImageRenderer(bounds: scroll.bounds).image { context in scroll.layer.render(in: context.cgContext) }
        }
    }

    static func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let match = find(type, in: subview) { return match }
        }
        return nil
    }
}

@MainActor
final class ReaderLegacySettingsDecodingTests: XCTestCase {
    func testHighlightStoreFallsBackToDefaultsForCorruptOrOldData() throws {
        let suite = "reader-highlight-legacy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: ReaderHighlightStore.storageKey)
        let corrupt = ReaderHighlightStore(defaults: defaults)
        XCTAssertTrue(corrupt.enabled)
        XCTAssertEqual(corrupt.builtInRules.map(\.id), ReaderHighlightRule.builtIns.map(\.id))

        // 只有部分字段的旧存档：缺的字段取默认值，内置规则的名称和正则用当前定义。
        let old = """
        {"version":1,"enabled":false,"rules":[{"id":"builtin.double","name":"旧名字","pattern":"x","lightColor":"112233"},
        {"id":"custom.a","pattern":"灯塔"},{"id":"custom.b"}]}
        """
        defaults.set(Data(old.utf8), forKey: ReaderHighlightStore.storageKey)
        let store = ReaderHighlightStore(defaults: defaults)
        XCTAssertFalse(store.enabled)
        XCTAssertEqual(store.rule(id: "builtin.double")?.name, "“对话”")
        XCTAssertEqual(store.rule(id: "builtin.double")?.lightColor, "112233")
        XCTAssertEqual(store.rule(id: "custom.a")?.name, "规则")
        XCTAssertEqual(store.customRules.count, 2)
    }

    func testCustomDarkThemeResolvesAsDark() throws {
        let suite = "reader-custom-dark-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(ReaderStylePreset.customDark(defaults: defaults).isDark)
        XCTAssertEqual(ReaderStylePreset.customDark(defaults: defaults).background.readerHex, ReaderStylePreset.defaultCustomDarkBackground)
        defaults.set("102030", forKey: ReaderStylePreset.customDarkBackgroundKey)
        XCTAssertEqual(ReaderStylePreset.custom(dark: true, defaults: defaults).background.readerHex, "102030")
        XCTAssertFalse(ReaderStylePreset.custom(dark: false, defaults: defaults).isDark)
        XCTAssertTrue(ReaderStylePreset.resolve(ReaderStylePreset.customDarkID).isCustom)
        XCTAssertEqual(ReaderStylePreset.customKeys(dark: true).useImage, ReaderCustomThemeImage.darkUseKey)
        XCTAssertNil(ReaderCustomThemeImage.activeImageSide(for: ReaderStylePreset.resolve("night"), defaults: defaults))
        defaults.set(true, forKey: ReaderCustomThemeImage.darkUseKey)
        XCTAssertEqual(ReaderCustomThemeImage.activeImageSide(for: ReaderStylePreset.customDark(defaults: defaults), defaults: defaults), true)
    }

    func testThemeIDsFromOlderVersionsResolve() {
        XCTAssertEqual(ReaderStylePreset.resolve("dark").id, "night")
        XCTAssertEqual(ReaderStylePreset.resolve("light").id, "preset1")
        XCTAssertEqual(ReaderStylePreset.resolve("paper").id, "parchment")
        XCTAssertEqual(ReaderStylePreset.resolve("removed").id, "wechat")
        XCTAssertTrue(ReaderStylePreset.resolve("dark").isDark)
    }
}

/// 朗读：长段落拆片、等下一章时暂停、锁屏封面（占位封面 / 内嵌封面）、关掉阅读页的会话状态。
@MainActor
final class ReadAloudTests: XCTestCase {
    func testLongParagraphIsChunkedAtSentenceEnds() {
        let sentence = "这是一个用来测试朗读拆分的句子，里面有逗号。"
        let paragraph = String(repeating: sentence, count: 30)
        let pieces = ReaderSpeechTextCleaner.chunks(paragraph, limit: 120)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { $0.count <= 120 })
        XCTAssertTrue(pieces.dropLast().allSatisfy { $0.hasSuffix("。") }, "优先在句号处断开")
        XCTAssertEqual(pieces.joined(), paragraph)
        XCTAssertEqual(ReaderSpeechTextCleaner.chunks("短句。", limit: 120), ["短句。"])
    }

    func testEmptyChapterContinuesAndPauseIsHeldWhileWaitingForNextChapter() {
        let controller = ReaderSpeechController()
        var finished = 0
        controller.onFinished = { finished += 1 }
        // 只有空白的一章：直接当作读完，交给 onFinished 接着读下一章（不会卡住）。
        controller.speak("   \n ", continuesAcrossChapters: true)
        XCTAssertEqual(finished, 1)
        XCTAssertTrue(controller.isWaitingForChapter)
        XCTAssertTrue(controller.isActive)
        // 等下一章时暂停：下一章到了先不读，保持暂停。
        controller.togglePause()
        XCTAssertTrue(controller.isPaused)
        controller.speak("下一章的第一段。", continuesAcrossChapters: true)
        XCTAssertTrue(controller.isPaused)
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertFalse(controller.isWaitingForChapter)
        controller.stop()
        XCTAssertFalse(controller.isActive)
    }

    func testArtworkPlaceholderAndInlineCover() async {
        let placeholder = ReadAloudArtwork.placeholder(title: "测试书名", author: "作者")
        XCTAssertEqual(placeholder.size, CGSize(width: 600, height: 800))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 6)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 6))
        }
        let dataURL = "data:image/png;base64," + (image.pngData()?.base64EncodedString() ?? "")
        let loaded = await ReadAloudArtwork.load(cover: dataURL, bookUrl: "https://example.invalid/book")
        XCTAssertNotNil(loaded, "内嵌封面（本地书）用作锁屏封面")
    }

    func testReaderAppearanceIsCountedAndInactiveSpeechIsNotDetached() {
        let session = ReadAloudSession.shared
        let before = session.visibleReaders
        session.readerAppeared(bookUrl: "test://book", model: nil, bridge: nil)
        XCTAssertEqual(session.visibleReaders, before + 1)
        session.readerDisappeared(bookUrl: "test://book")
        XCTAssertEqual(session.visibleReaders, before)
        XCTAssertFalse(session.isDetached, "没在朗读时关掉阅读页不进入后台朗读")
    }
}

/// 左边缘右滑合上书、朗读面板的语速档位与「语速跟随系统」迁移。
@MainActor
final class ReaderEdgeSwipeAndSpeechPanelTests: XCTestCase {
    func testEdgeSwipeOnlyStartsAtTheLeftEdgeAndHorizontally() {
        XCTAssertTrue(ReaderEdgeSwipePolicy.shouldBegin(initialX: 8, translation: .zero))
        XCTAssertTrue(ReaderEdgeSwipePolicy.shouldBegin(initialX: 18, translation: CGPoint(x: 12, y: 4)))
        XCTAssertFalse(ReaderEdgeSwipePolicy.shouldBegin(initialX: 60, translation: CGPoint(x: 30, y: 0)), "离边缘远的拖动留给翻页")
        XCTAssertFalse(ReaderEdgeSwipePolicy.shouldBegin(initialX: 10, translation: CGPoint(x: -12, y: 0)), "向左拖不是合上书")
        XCTAssertFalse(ReaderEdgeSwipePolicy.shouldBegin(initialX: 10, translation: CGPoint(x: 5, y: 30)), "竖着拖不是合上书")
    }

    func testEdgeSwipeClosesByDistanceOrFlick() {
        XCTAssertEqual(ReaderEdgeSwipePolicy.progress(translationX: 195, width: 390), 0.5, accuracy: 0.001)
        XCTAssertEqual(ReaderEdgeSwipePolicy.progress(translationX: -20, width: 390), 0)
        XCTAssertTrue(ReaderEdgeSwipePolicy.shouldClose(progress: 0.3, velocityX: 0))
        XCTAssertFalse(ReaderEdgeSwipePolicy.shouldClose(progress: 0.1, velocityX: 100))
        XCTAssertTrue(ReaderEdgeSwipePolicy.shouldClose(progress: 0.05, velocityX: 900), "快速右甩直接合上")
        XCTAssertFalse(ReaderEdgeSwipePolicy.shouldClose(progress: 0.6, velocityX: -900), "往回甩弹回")
        let card = ReaderEdgeSwipePolicy.cardTransform(progress: 1, translationX: 390)
        XCTAssertEqual(card.scale, 0.88, accuracy: 0.001)
        XCTAssertEqual(card.offsetX, 195, accuracy: 0.001)
        XCTAssertEqual(ReaderEdgeSwipePolicy.cardTransform(progress: 0, translationX: 0).cornerRadius, 0)
    }

    func testSpeechRatePresetsAreStoredExactlyAndFollowSystemMigrates() {
        for preset in ReaderSpeechRatePreset.presets {
            let stored = ReaderSpeechRate.rate(for: preset)
            XCTAssertEqual(ReaderSpeechRate.multiplier(rate: stored, followsSystem: false), preset, accuracy: 0.001,
                           "语速档位 \(preset) 存下来再读出来不变")
        }
        XCTAssertEqual(ReaderSpeechRatePreset.stepped(1.0, by: 1), 1.1, accuracy: 0.001)
        XCTAssertEqual(ReaderSpeechRatePreset.stepped(0.5, by: -1), 0.5, accuracy: 0.001)
        XCTAssertEqual(ReaderSpeechRatePreset.stepped(5.0, by: 1), 5.0, accuracy: 0.001)

        let defaults = UserDefaults(suiteName: "speech-migration-\(UUID().uuidString)")!
        defaults.set(true, forKey: "ttsFollowSys")
        defaults.set(20, forKey: "ttsSpeechRate")
        ReaderSpeechRate.migrateFollowSystem(defaults)
        XCTAssertFalse(defaults.bool(forKey: "ttsFollowSys"))
        XCTAssertEqual(defaults.integer(forKey: "ttsSpeechRate"), 5, "跟随系统就是 1 倍语速")
    }
}

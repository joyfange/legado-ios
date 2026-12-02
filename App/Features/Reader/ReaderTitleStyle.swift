import SwiftUI
import UIKit
import UniformTypeIdentifiers
#if SWIFT_PACKAGE
import LegadoCore
#endif

// 章节标题样式（参考应用 1:1）：显示章节标题 / 高级 CSS 样式、六个官方预设、我的预设、
// 浅色 / 深色分别预览和微调、可视化设计器（元素 · 样式 · 资源 · 源码）、HTML 模板编辑、导入导出样式文件。
// 标题由一组「元素」组成（章节数、章节名、文本、装饰线、线条、色块、图片），HTML / CSS 是这组元素的文字形式：
// 设计器的「源码」和「编辑模板」改完后按同样的规则读回元素，阅读页始终用同一套排版画标题。

// MARK: - 模型

enum ReaderTitleElementKind: String, Codable, CaseIterable, Identifiable {
    case chapterNumber, chapterName, text, ornament, line, block, image

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chapterNumber: "章节数"
        case .chapterName: "章节名"
        case .text: "文本"
        case .ornament: "装饰线"
        case .line: "线条"
        case .block: "色块"
        case .image: "图片"
        }
    }

    var icon: String {
        switch self {
        case .chapterNumber: "number"
        case .chapterName: "text.alignleft"
        case .text: "textformat"
        case .ornament: "minus"
        case .line: "line.diagonal"
        case .block: "rectangle"
        case .image: "photo"
        }
    }

    /// HTML 里的 data-qr-type。
    var htmlType: String {
        switch self {
        case .chapterNumber: "chapterNumber"
        case .chapterName: "chapterName"
        case .text: "text"
        case .ornament: "ornament"
        case .line: "line"
        case .block: "block"
        case .image: "image"
        }
    }

    var isTextual: Bool { self == .chapterNumber || self == .chapterName || self == .text }
}

struct ReaderTitleElement: Codable, Identifiable, Equatable {
    var id = "qr-" + UUID().uuidString.prefix(8).lowercased()
    var kind: ReaderTitleElementKind
    /// 文本元素的文字（章节数、章节名用当前章节的值）。
    var text = ""
    var hidden = false
    var locked = false
    /// 0 左 · 1 居中 · 2 右
    var align = 1
    /// 字号：正文字号的倍数（em）。
    var fontScale = 1.0
    /// CSS 字重 100…900
    var weight = 400
    var italic = false
    /// 空 = 跟随正文颜色（浅色 / 深色自动适配）。
    var colorHex = ""
    var opacity = 1.0
    /// 字间距（px）
    var letterSpacing = 0.0
    var marginTop = 0.0
    var marginBottom = 0.0
    var underline = false
    var strokeWidth = 0.0
    var strokeHex = "#000000"
    /// CSS text-shadow，例如 "0 2px 6px rgba(0,0,0,.2)"
    var shadow = ""
    var cornerRadius = 0.0
    /// 线条 / 色块 / 图片 / 装饰线的宽度（pt）
    var width = 60.0
    /// 线条粗细 / 色块高度 / 图片高度（pt）
    var height = 1.0
    /// 色块颜色；空 = 跟随正文颜色
    var backgroundHex = ""
    /// 「竖线引用」：文字前画一道竖线。
    var leadingBar = false
    /// 资源里的图片文件名。
    var imageName = ""

    init(kind: ReaderTitleElementKind) {
        self.kind = kind
        switch kind {
        case .chapterNumber:
            fontScale = 0.72; opacity = 0.55; letterSpacing = 1
        case .chapterName:
            fontScale = 1.3; weight = 500
        case .text:
            text = "◇ ◆ ◇"; fontScale = 0.7; opacity = 0.35; letterSpacing = 6
        case .ornament:
            width = 90; height = 1; opacity = 0.5
        case .line:
            width = 60; height = 1; opacity = 0.3
        case .block:
            width = 40; height = 4; cornerRadius = 2; opacity = 0.6
        case .image:
            width = 120; height = 40
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, text, hidden, locked, align, fontScale, weight, italic, colorHex, opacity, letterSpacing,
             marginTop, marginBottom, underline, strokeWidth, strokeHex, shadow, cornerRadius, width, height,
             backgroundHex, leadingBar, imageName
    }

    /// 导入的文件缺字段时取默认值，不让整个样式读不出来。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = (try? c.decode(ReaderTitleElementKind.self, forKey: .kind)) ?? .text
        self.init(kind: kind)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        id = v(.id, id); text = v(.text, text); hidden = v(.hidden, hidden); locked = v(.locked, locked)
        align = v(.align, align); fontScale = v(.fontScale, fontScale); weight = v(.weight, weight)
        italic = v(.italic, italic); colorHex = v(.colorHex, colorHex); opacity = v(.opacity, opacity)
        letterSpacing = v(.letterSpacing, letterSpacing); marginTop = v(.marginTop, marginTop)
        marginBottom = v(.marginBottom, marginBottom); underline = v(.underline, underline)
        strokeWidth = v(.strokeWidth, strokeWidth); strokeHex = v(.strokeHex, strokeHex); shadow = v(.shadow, shadow)
        cornerRadius = v(.cornerRadius, cornerRadius); width = v(.width, width); height = v(.height, height)
        backgroundHex = v(.backgroundHex, backgroundHex); leadingBar = v(.leadingBar, leadingBar)
        imageName = v(.imageName, imageName)
    }

    /// 图层列表里显示的名字：「章节名：章节名」「文本：◇ ◆ ◇」。
    var layerTitle: String {
        switch kind {
        case .chapterNumber: "章节数：章节数"
        case .chapterName: "章节名：章节名"
        case .text: "文本：\(text)"
        default: kind.title
        }
    }
}

struct ReaderTitleTemplate: Codable, Equatable {
    var elements: [ReaderTitleElement]
    /// 上方间距（pt）
    var topSpacing = 16.0
    /// 与正文间距（pt）
    var bottomSpacing = 24.0
    /// 设计器画布高度（pt）
    var canvasHeight = 120.0

    init(elements: [ReaderTitleElement], topSpacing: Double = 16, bottomSpacing: Double = 24, canvasHeight: Double = 120) {
        self.elements = elements
        self.topSpacing = topSpacing
        self.bottomSpacing = bottomSpacing
        self.canvasHeight = canvasHeight
    }

    private enum CodingKeys: String, CodingKey { case elements, topSpacing, bottomSpacing, canvasHeight }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        elements = (try? c.decodeIfPresent([ReaderTitleElement].self, forKey: .elements)) ?? []
        topSpacing = (try? c.decodeIfPresent(Double.self, forKey: .topSpacing)) ?? 16
        bottomSpacing = (try? c.decodeIfPresent(Double.self, forKey: .bottomSpacing)) ?? 24
        canvasHeight = (try? c.decodeIfPresent(Double.self, forKey: .canvasHeight)) ?? 120
    }
}

struct ReaderTitleMyPreset: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name: String
    var light: ReaderTitleTemplate
    var dark: ReaderTitleTemplate
}

struct ReaderTitleStyleConfig: Codable, Equatable {
    /// 高级 CSS 样式：开启后用预设 / 设计器排版标题；关闭时用简单样式（标题位置、字号、颜色等）。
    var advanced = true
    /// 当前选中的官方预设（改过以后仍记着从哪个预设开始）。
    var presetID = "simple"
    var light: ReaderTitleTemplate
    var dark: ReaderTitleTemplate
    /// 跟随阅读字体：章节数、章节名都用正文字体。
    var followReadingFont = false
    /// 字体："system" 系统字体 · "serif" 宋体 · "reading" 跟随阅读字体 · 其余为导入的字体文件名
    var numberFont = "system"
    var nameFont = "reading"
    /// 章节数提取正则：第一个捕获组是章节数，第二个是章节名。
    var numberRegex = ReaderTitleStyleConfig.defaultRegex
    var myPresets: [ReaderTitleMyPreset] = []

    static let defaultRegex = "^\\s*(第\\s*[0-9零〇一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟]+\\s*[章节回卷集部篇话幕])\\s*[:：、.·\\-—]?\\s*(.*)$"

    init() {
        let preset = ReaderTitlePresets.simple
        light = preset.template
        dark = preset.template
    }

    private enum CodingKeys: String, CodingKey {
        case advanced, presetID, light, dark, followReadingFont, numberFont, nameFont, numberRegex, myPresets
    }

    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        advanced = v(.advanced, advanced); presetID = v(.presetID, presetID)
        light = v(.light, light); dark = v(.dark, dark)
        followReadingFont = v(.followReadingFont, followReadingFont)
        numberFont = v(.numberFont, numberFont); nameFont = v(.nameFont, nameFont)
        numberRegex = v(.numberRegex, numberRegex); myPresets = v(.myPresets, myPresets)
    }

    func template(dark: Bool) -> ReaderTitleTemplate { dark ? self.dark : light }

    mutating func setTemplate(_ value: ReaderTitleTemplate, dark: Bool) {
        if dark { self.dark = value } else { light = value }
    }
}

// MARK: - 官方预设

struct ReaderTitlePreset: Identifiable {
    let id: String
    let name: String
    let icon: String
    let template: ReaderTitleTemplate
}

enum ReaderTitlePresets {
    private static func element(_ kind: ReaderTitleElementKind, _ edit: (inout ReaderTitleElement) -> Void) -> ReaderTitleElement {
        var value = ReaderTitleElement(kind: kind)
        value.id = "qr-" + kind.htmlType.lowercased()
        edit(&value)
        return value
    }

    static let simple = ReaderTitlePreset(id: "simple", name: "简约居中", icon: "text.aligncenter", template: .init(elements: [
        element(.text) { $0.id = "qr-decoration-0"; $0.text = "◇ ◆ ◇"; $0.fontScale = 0.7; $0.opacity = 0.3; $0.letterSpacing = 6; $0.marginBottom = 8 },
        element(.chapterName) { $0.fontScale = 1.3; $0.weight = 500; $0.marginBottom = 4 },
        element(.chapterNumber) { $0.fontScale = 0.72; $0.opacity = 0.5; $0.letterSpacing = 1 }
    ], topSpacing: 16, bottomSpacing: 24))

    static let ink = ReaderTitlePreset(id: "ink", name: "水墨留白", icon: "drop", template: .init(elements: [
        element(.chapterNumber) { $0.fontScale = 0.7; $0.opacity = 0.45; $0.letterSpacing = 5; $0.marginBottom = 10 },
        element(.chapterName) { $0.fontScale = 1.45; $0.weight = 300; $0.letterSpacing = 3 },
        element(.line) { $0.width = 28; $0.height = 1; $0.opacity = 0.35; $0.marginTop = 16 }
    ], topSpacing: 40, bottomSpacing: 36))

    static let quote = ReaderTitlePreset(id: "quote", name: "竖线引用", icon: "text.quote", template: .init(elements: [
        element(.chapterNumber) { $0.align = 0; $0.fontScale = 0.75; $0.opacity = 0.5; $0.letterSpacing = 1; $0.marginBottom = 4 },
        element(.chapterName) { $0.align = 0; $0.fontScale = 1.3; $0.weight = 600; $0.leadingBar = true }
    ], topSpacing: 18, bottomSpacing: 26))

    static let divider = ReaderTitlePreset(id: "divider", name: "上下分隔", icon: "line.3.horizontal", template: .init(elements: [
        element(.line) { $0.id = "qr-line-top"; $0.width = 150; $0.opacity = 0.22; $0.marginBottom = 12 },
        element(.chapterName) { $0.fontScale = 1.25; $0.weight = 500; $0.marginBottom = 4 },
        element(.chapterNumber) { $0.fontScale = 0.72; $0.opacity = 0.5; $0.letterSpacing = 2; $0.marginBottom = 12 },
        element(.line) { $0.id = "qr-line-bottom"; $0.width = 150; $0.opacity = 0.22 }
    ], topSpacing: 18, bottomSpacing: 24))

    static let right = ReaderTitlePreset(id: "right", name: "右对齐", icon: "text.alignright", template: .init(elements: [
        element(.chapterNumber) { $0.align = 2; $0.fontScale = 0.75; $0.opacity = 0.5; $0.letterSpacing = 2; $0.marginBottom = 4 },
        element(.chapterName) { $0.align = 2; $0.fontScale = 1.35; $0.weight = 600 },
        element(.line) { $0.align = 2; $0.width = 40; $0.height = 2; $0.opacity = 0.4; $0.marginTop = 10 }
    ], topSpacing: 20, bottomSpacing: 26))

    static let diamond = ReaderTitlePreset(id: "diamond", name: "菱形装饰", icon: "suit.diamond", template: .init(elements: [
        element(.ornament) { $0.width = 110; $0.height = 1; $0.opacity = 0.45; $0.marginBottom = 10 },
        element(.chapterName) { $0.fontScale = 1.35; $0.weight = 600; $0.marginBottom = 6 },
        element(.chapterNumber) { $0.fontScale = 0.72; $0.opacity = 0.5; $0.letterSpacing = 2 }
    ], topSpacing: 20, bottomSpacing: 26))

    static let all: [ReaderTitlePreset] = [simple, ink, quote, divider, right, diamond]

    static func find(_ id: String) -> ReaderTitlePreset? { all.first { $0.id == id } }
}

// MARK: - 存储

enum ReaderTitleStyleStore {
    static let key = "readerTitleStyle.v1"
    /// 改了样式就加一，阅读页据此重新排版。
    static let revisionKey = "readerTitleStyleRevision"

    nonisolated(unsafe) private static var cached: (revision: Int, config: ReaderTitleStyleConfig)?

    static func load() -> ReaderTitleStyleConfig {
        let revision = UserDefaults.standard.integer(forKey: revisionKey)
        if let cached, cached.revision == revision { return cached.config }
        var config = ReaderTitleStyleConfig()
        if let data = UserDefaults.standard.data(forKey: key),
           let value = try? JSONDecoder().decode(ReaderTitleStyleConfig.self, from: data) {
            config = value
        }
        cached = (revision, config)
        return config
    }

    static func save(_ config: ReaderTitleStyleConfig) {
        guard let data = try? JSONEncoder().encode(config) else { return }
        UserDefaults.standard.set(data, forKey: key)
        let revision = UserDefaults.standard.integer(forKey: revisionKey) &+ 1
        cached = (revision, config)
        UserDefaults.standard.set(revision, forKey: revisionKey)
    }

    // MARK: 图片资源

    static var assetDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/title-assets", isDirectory: true)
    }

    static func assetNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: assetDirectory.path)) ?? [])
            .filter { ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted()
    }

    static func saveAsset(_ data: Data, ext: String = "png") throws -> String {
        try FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)
        let name = "asset-\(UUID().uuidString.prefix(8).lowercased()).\(ext)"
        try data.write(to: assetDirectory.appendingPathComponent(name), options: .atomic)
        return name
    }

    nonisolated(unsafe) private static let imageCache = NSCache<NSString, UIImage>()

    static func assetImage(_ name: String) -> UIImage? {
        guard !name.isEmpty else { return nil }
        if let image = imageCache.object(forKey: name as NSString) { return image }
        guard let image = UIImage(contentsOfFile: assetDirectory.appendingPathComponent(name).path) else { return nil }
        imageCache.setObject(image, forKey: name as NSString)
        return image
    }

    // MARK: 样式文件

    struct ExportFile: Codable {
        var format = "legado.ios.titleStyle"
        var version = 1
        var light: ReaderTitleTemplate
        var dark: ReaderTitleTemplate
        var followReadingFont: Bool?
        var numberFont: String?
        var nameFont: String?
        var numberRegex: String?
        /// 图片资源（文件名 → base64），导入时还原。
        var assets: [String: String]?
    }

    static func exportURL(_ config: ReaderTitleStyleConfig) -> URL? {
        var assets: [String: String] = [:]
        for element in config.light.elements + config.dark.elements where element.kind == .image {
            if let data = try? Data(contentsOf: assetDirectory.appendingPathComponent(element.imageName)) {
                assets[element.imageName] = data.base64EncodedString()
            }
        }
        let file = ExportFile(light: config.light, dark: config.dark, followReadingFont: config.followReadingFont,
                              numberFont: config.numberFont, nameFont: config.nameFont, numberRegex: config.numberRegex,
                              assets: assets.isEmpty ? nil : assets)
        guard let data = try? JSONEncoder().encode(file) else { return nil }
        return ThemeFileCodec.write(data, kind: .titleStyle, name: "章节标题样式")
    }

    static func importFile(_ url: URL, into config: inout ReaderTitleStyleConfig) throws {
        let data = try ThemeFileCodec.open(contentsOf: url, expecting: .titleStyle)
        guard var file = try? JSONDecoder().decode(ExportFile.self, from: data) else { throw ThemeFileCodec.CodecError.unreadable }
        try? FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)
        // 图片换成新文件名再保存：不会覆盖本机其它样式里同名的图片。
        var renamed: [String: String] = [:]
        for (name, base64) in file.assets ?? [:] {
            let ext = (name as NSString).pathExtension
            let fresh = "imported-" + UUID().uuidString.lowercased() + (ext.isEmpty ? "" : "." + ext)
            if let bytes = Data(base64Encoded: base64),
               (try? bytes.write(to: assetDirectory.appendingPathComponent(fresh), options: .atomic)) != nil {
                renamed[name] = fresh
            }
        }
        for index in file.light.elements.indices where file.light.elements[index].kind == .image {
            if let fresh = renamed[file.light.elements[index].imageName] { file.light.elements[index].imageName = fresh }
        }
        for index in file.dark.elements.indices where file.dark.elements[index].kind == .image {
            if let fresh = renamed[file.dark.elements[index].imageName] { file.dark.elements[index].imageName = fresh }
        }
        config.light = file.light
        config.dark = file.dark
        if let value = file.followReadingFont { config.followReadingFont = value }
        if let value = file.numberFont { config.numberFont = value }
        if let value = file.nameFont { config.nameFont = value }
        if let value = file.numberRegex, !value.isEmpty { config.numberRegex = value }
        config.advanced = true
        config.presetID = ""
    }
}

// MARK: - 排版

struct ReaderTitleRenderContext {
    let config: ReaderTitleStyleConfig
    let template: ReaderTitleTemplate
    let bodyFont: UIFont
    let fontPath: String
    let fontSize: CGFloat
    let foreground: UIColor

    /// 阅读页当前要用的标题样式；关闭「高级 CSS 样式」时为 nil（用简单样式）。
    static func current(bodyFont: UIFont, fontPath: String, fontSize: CGFloat, foreground: UIColor,
                        background: UIColor, contentWidth: CGFloat) -> ReaderTitleRenderContext? {
        let config = ReaderTitleStyleStore.load()
        guard config.advanced else { return nil }
        return ReaderTitleRenderContext(config: config, template: config.template(dark: background.readerIsDark),
                                        bodyFont: bodyFont, fontPath: fontPath, fontSize: fontSize, foreground: foreground)
    }

    init(config: ReaderTitleStyleConfig, template: ReaderTitleTemplate, bodyFont: UIFont, fontPath: String,
         fontSize: CGFloat, foreground: UIColor) {
        self.config = config
        self.template = template
        self.bodyFont = bodyFont
        self.fontPath = fontPath
        self.fontSize = fontSize
        self.foreground = foreground
    }
}

extension UIColor {
    /// 背景色偏暗（用来判断阅读主题是深色还是浅色）。
    var readerIsDark: Bool {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return false }
        return 0.299 * red + 0.587 * green + 0.114 * blue < 0.45
    }
}

enum ReaderTitleRenderer {
    /// 标题正则编译一次复用：每次重绘标题都重新编译正则会拖慢翻页。
    nonisolated(unsafe) private static let expressionCache = NSCache<NSString, NSRegularExpression>()

    private static func cachedExpression(_ pattern: String) -> NSRegularExpression? {
        if let cached = expressionCache.object(forKey: pattern as NSString) { return cached }
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        expressionCache.setObject(expression, forKey: pattern as NSString)
        return expression
    }

    /// 把「第二章 木鸢」拆成章节数「第二章」和章节名「木鸢」；拆不出来时章节数为空、章节名是整个标题。
    static func split(_ title: String, regex: String) -> (number: String, name: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = regex.isEmpty ? ReaderTitleStyleConfig.defaultRegex : regex
        guard let expression = cachedExpression(pattern),
              let match = expression.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
              match.numberOfRanges >= 2 else {
            return ("", trimmed)
        }
        let ns = trimmed as NSString
        let number = match.range(at: 1).location == NSNotFound ? "" : ns.substring(with: match.range(at: 1))
        var name = ""
        if match.numberOfRanges >= 3, match.range(at: 2).location != NSNotFound {
            name = ns.substring(with: match.range(at: 2))
        }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return (number.isEmpty ? "" : number, number.isEmpty ? trimmed : "") }
        return (number.trimmingCharacters(in: .whitespaces), name)
    }

    static func color(_ hex: String, fallback: UIColor, opacity: Double) -> UIColor {
        let base = UIColor(readerHex: hex) ?? fallback
        return base.withAlphaComponent(base.cgColor.alpha * CGFloat(min(max(opacity, 0), 1)))
    }

    static func font(spec: String, context: ReaderTitleRenderContext, size: CGFloat, weight: Int, italic: Bool) -> UIFont {
        let uiWeight: UIFont.Weight = switch weight {
        case ..<250: .ultraLight
        case ..<350: .light
        case ..<450: .regular
        case ..<550: .medium
        case ..<650: .semibold
        case ..<750: .bold
        default: .heavy
        }
        let legacyWeight = weight >= 600 ? 1 : (weight <= 300 ? 2 : 0)
        var font: UIFont
        let effective = context.config.followReadingFont ? "reading" : spec
        switch effective {
        case "reading":
            font = ReaderFontStore.font(at: context.fontPath, size: size, weight: legacyWeight)
                ?? (context.fontPath.isEmpty && weight < 550
                    ? context.bodyFont.withSize(size)
                    : UIFont.systemFont(ofSize: size, weight: uiWeight))
        case "serif":
            font = UIFont(name: weight >= 550 ? "STSongti-SC-Bold" : "STSongti-SC-Regular", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: uiWeight)
        case "system", "":
            font = UIFont.systemFont(ofSize: size, weight: uiWeight)
        default:
            let path = ReaderFontStore.directory.appendingPathComponent(effective).path
            font = ReaderFontStore.font(at: path, size: size, weight: legacyWeight)
                ?? UIFont.systemFont(ofSize: size, weight: uiWeight)
        }
        if italic, let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        return font
    }

    static func shadow(_ css: String) -> NSShadow? {
        let text = css.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != "none" else { return nil }
        var colorPart = ""
        var rest = text
        if let range = text.range(of: "rgba?\\([^)]*\\)", options: .regularExpression) {
            colorPart = String(text[range])
            rest.removeSubrange(range)
        } else if let range = text.range(of: "#[0-9a-fA-F]{6}", options: .regularExpression) {
            colorPart = String(text[range])
            rest.removeSubrange(range)
        }
        let numbers = rest.split(separator: " ").compactMap { Double($0.replacingOccurrences(of: "px", with: "")) }
        guard numbers.count >= 2 else { return nil }
        let shadow = NSShadow()
        shadow.shadowOffset = CGSize(width: numbers[0], height: numbers[1])
        shadow.shadowBlurRadius = numbers.count >= 3 ? CGFloat(numbers[2]) : 0
        shadow.shadowColor = ReaderTitleCSS.parseColor(colorPart) ?? UIColor.black.withAlphaComponent(0.25)
        return shadow
    }

    /// 线条 / 色块 / 装饰线 / 图片画成图片附件。
    static func attachmentImage(_ element: ReaderTitleElement, color ink: UIColor) -> UIImage? {
        let color = ink
        let width = CGFloat(min(max(element.width, 1), 600))
        switch element.kind {
        case .line, .block:
            let height = CGFloat(min(max(element.height, 0.5), 200))
            let fill = element.kind == .block ? plainColor(element.backgroundHex, fallback: ink) : ink
            return UIGraphicsImageRenderer(size: CGSize(width: width, height: height)).image { _ in
                fill.setFill()
                UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: width, height: height),
                             cornerRadius: CGFloat(min(element.cornerRadius, Double(height) / 2))).fill()
            }
        case .ornament:
            let thickness = CGFloat(min(max(element.height, 0.5), 6))
            let diamond: CGFloat = 7
            let height = max(diamond, thickness) + 2
            return UIGraphicsImageRenderer(size: CGSize(width: width, height: height)).image { _ in
                color.setFill()
                let mid = height / 2
                let gap: CGFloat = 6
                let lineWidth = (width - diamond - gap * 2) / 2
                UIBezierPath(rect: CGRect(x: 0, y: mid - thickness / 2, width: max(lineWidth, 0), height: thickness)).fill()
                UIBezierPath(rect: CGRect(x: width - max(lineWidth, 0), y: mid - thickness / 2, width: max(lineWidth, 0), height: thickness)).fill()
                let path = UIBezierPath()
                path.move(to: CGPoint(x: width / 2, y: mid - diamond / 2))
                path.addLine(to: CGPoint(x: width / 2 + diamond / 2, y: mid))
                path.addLine(to: CGPoint(x: width / 2, y: mid + diamond / 2))
                path.addLine(to: CGPoint(x: width / 2 - diamond / 2, y: mid))
                path.close()
                path.fill()
            }
        case .image:
            guard let image = ReaderTitleStyleStore.assetImage(element.imageName) else { return nil }
            let height = CGFloat(min(max(element.height, 1), 400))
            let ratio = min(width / max(image.size.width, 1), height / max(image.size.height, 1))
            let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            return UIGraphicsImageRenderer(size: size).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size), blendMode: .normal, alpha: CGFloat(element.opacity))
            }
        default:
            return nil
        }
    }

    private static func plainColor(_ hex: String, fallback: UIColor) -> UIColor {
        UIColor(readerHex: hex) ?? fallback
    }

    /// 一章的标题块（以换行结尾）。ranges 回传每个元素在结果里的范围（设计器画选中框用）。
    static func attributedTitle(_ title: String, context: ReaderTitleRenderContext,
                                ranges: UnsafeMutablePointer<[String: NSRange]>? = nil) -> NSAttributedString {
        let parts = split(title, regex: context.config.numberRegex)
        let output = NSMutableAttributedString()
        let visible = context.template.elements.filter { !$0.hidden }
        guard !visible.isEmpty else { return output }
        for (index, element) in visible.enumerated() {
            let start = output.length
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = element.align == 0 ? .left : (element.align == 2 ? .right : .center)
            paragraph.paragraphSpacingBefore = CGFloat(element.marginTop) + (index == 0 ? CGFloat(context.template.topSpacing) : 0)
            paragraph.paragraphSpacing = CGFloat(element.marginBottom) + (index == visible.count - 1 ? CGFloat(context.template.bottomSpacing) : 0)
            paragraph.lineBreakMode = .byWordWrapping
            let size = max(6, context.fontSize * CGFloat(element.fontScale))
            let ink = ReaderTitleRenderer.color(element.colorHex, fallback: context.foreground, opacity: element.opacity)
            if element.kind.isTextual {
                let text: String = switch element.kind {
                case .chapterNumber: parts.number
                case .chapterName: parts.name.isEmpty ? title : parts.name
                default: element.text
                }
                // 章节数为空（标题里没有「第几章」）时这一行不画，免得多出空行。
                if text.isEmpty { continue }
                let spec = element.kind == .chapterNumber ? context.config.numberFont : context.config.nameFont
                let font = self.font(spec: spec, context: context, size: size, weight: element.weight, italic: element.italic)
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: ink, .paragraphStyle: paragraph, .kern: CGFloat(element.letterSpacing)
                ]
                if element.underline {
                    attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attributes[.underlineColor] = ink
                }
                if element.strokeWidth > 0 {
                    attributes[.strokeWidth] = -CGFloat(element.strokeWidth) / size * 100
                    attributes[.strokeColor] = UIColor(readerHex: element.strokeHex) ?? .black
                }
                if let shadow = shadow(element.shadow) { attributes[.shadow] = shadow }
                if element.leadingBar {
                    let bar = UIGraphicsImageRenderer(size: CGSize(width: 3.5, height: font.capHeight * 1.5)).image { _ in
                        ink.setFill()
                        UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 3.5, height: font.capHeight * 1.5), cornerRadius: 1.75).fill()
                    }
                    let attachment = NSTextAttachment()
                    attachment.image = bar
                    attachment.bounds = CGRect(x: 0, y: (font.capHeight - font.capHeight * 1.5) / 2, width: 3.5, height: font.capHeight * 1.5)
                    let barString = NSMutableAttributedString(attachment: attachment)
                    barString.addAttributes([.paragraphStyle: paragraph, .font: font], range: NSRange(location: 0, length: barString.length))
                    output.append(barString)
                    output.append(NSAttributedString(string: "  ", attributes: attributes))
                }
                output.append(NSAttributedString(string: text, attributes: attributes))
            } else if let image = attachmentImage(element, color: ink) {
                let attachment = NSTextAttachment()
                attachment.image = image
                attachment.bounds = CGRect(x: 0, y: 0, width: image.size.width, height: image.size.height)
                let piece = NSMutableAttributedString(attachment: attachment)
                piece.addAttributes([.paragraphStyle: paragraph, .font: UIFont.systemFont(ofSize: 2)],
                                    range: NSRange(location: 0, length: piece.length))
                output.append(piece)
            } else {
                continue
            }
            let lineFont = (output.attribute(.font, at: max(output.length - 1, 0), effectiveRange: nil) as? UIFont)
                ?? UIFont.systemFont(ofSize: 2)
            output.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph, .font: lineFont]))
            ranges?.pointee[element.id] = NSRange(location: start, length: output.length - start - 1)
        }
        return output
    }
}

// MARK: - HTML / CSS

/// 元素与 HTML / CSS 互转：设计器「源码」、模板编辑、导出都用这一份。
enum ReaderTitleCSS {
    static func alignName(_ value: Int) -> String { value == 0 ? "left" : (value == 2 ? "right" : "center") }

    static func colorCSS(_ hex: String) -> String? {
        guard let color = UIColor(readerHex: hex) else { return nil }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return "rgb(\(Int(r * 255)), \(Int(g * 255)), \(Int(b * 255)))"
    }

    static func parseColor(_ raw: String) -> UIColor? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("#") {
            var hex = String(text.dropFirst())
            if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
            return UIColor(readerHex: hex)
        }
        if text.hasPrefix("rgb") {
            let numbers = text.replacingOccurrences(of: "rgba", with: "").replacingOccurrences(of: "rgb", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "() "))
                .split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard numbers.count >= 3 else { return nil }
            let alpha = numbers.count >= 4 ? numbers[3] : 1
            return UIColor(red: numbers[0] / 255, green: numbers[1] / 255, blue: numbers[2] / 255, alpha: alpha)
        }
        let named: [String: String] = ["black": "000000", "white": "FFFFFF", "red": "FF0000", "gray": "808080", "grey": "808080"]
        return named[text].flatMap { UIColor(readerHex: $0) }
    }

    static func hex(from color: UIColor) -> String { color.readerHex }

    static func className(_ element: ReaderTitleElement) -> String {
        switch element.kind {
        case .chapterNumber: "qr-title-number"
        case .chapterName: "qr-title-name"
        default: "qr-title-\(element.kind.htmlType.lowercased())"
        }
    }

    /// 每个元素一条规则，外加画布本身。
    static func css(_ template: ReaderTitleTemplate) -> String {
        var lines = [
            ".qr-title-canvas {",
            "  position: relative;",
            "  width: 100%;",
            "  height: \(Int(template.canvasHeight))px;",
            "  overflow: hidden;",
            "  box-sizing: border-box;",
            "  background-color: transparent;",
            "  padding-top: \(Int(template.topSpacing))px;",
            "  padding-bottom: \(Int(template.bottomSpacing))px;",
            "}"
        ]
        for element in template.elements {
            lines.append("[data-qr-id=\"\(element.id)\"] {")
            lines.append("  text-align: \(alignName(element.align));")
            if element.kind.isTextual {
                lines.append("  font-size: \(trim(element.fontScale))em;")
                lines.append("  font-weight: \(element.weight);")
                if element.italic { lines.append("  font-style: italic;") }
                if element.letterSpacing != 0 { lines.append("  letter-spacing: \(trim(element.letterSpacing))px;") }
                if let color = colorCSS(element.colorHex) { lines.append("  color: \(color);") }
                if element.underline { lines.append("  text-decoration: underline;") }
                if element.strokeWidth > 0 {
                    lines.append("  -webkit-text-stroke: \(trim(element.strokeWidth))px \(colorCSS(element.strokeHex) ?? "#000");")
                }
                if !element.shadow.isEmpty { lines.append("  text-shadow: \(element.shadow);") }
                if element.leadingBar { lines.append("  border-left: 3px solid currentColor;") }
                lines.append("  font-family: \(element.kind == .chapterNumber ? "章节数字体" : "章节名字体");")
            } else {
                lines.append("  width: \(trim(element.width))px;")
                lines.append("  height: \(trim(element.height))px;")
                if element.cornerRadius > 0 { lines.append("  border-radius: \(trim(element.cornerRadius))px;") }
                if let color = colorCSS(element.kind == .block ? element.backgroundHex : element.colorHex) {
                    lines.append("  background-color: \(color);")
                }
            }
            lines.append("  opacity: \(trim(element.opacity));")
            lines.append("  margin-top: \(trim(element.marginTop))px;")
            lines.append("  margin-bottom: \(trim(element.marginBottom))px;")
            if element.hidden { lines.append("  display: none;") }
            lines.append("}")
        }
        return lines.joined(separator: "\n")
    }

    static func html(_ template: ReaderTitleTemplate) -> String {
        var lines = ["<div class=\"qr-title-canvas\">"]
        for element in template.elements {
            let attributes = "class=\"\(className(element))\" data-qr-id=\"\(element.id)\" data-qr-type=\"\(element.kind.htmlType)\""
            switch element.kind {
            case .chapterNumber: lines.append("  <p \(attributes)>章节数</p>")
            case .chapterName: lines.append("  <h2 \(attributes)>章节名</h2>")
            case .text: lines.append("  <div \(attributes)>\(escape(element.text))</div>")
            case .image: lines.append("  <img \(attributes) src=\"\(escape(element.imageName))\">")
            default: lines.append("  <div \(attributes)></div>")
            }
        }
        lines.append("</div>")
        return lines.joined(separator: "\n")
    }

    /// 「编辑模板」里的完整模板：样式写成行内 style，占位符可直接插入。
    static func template(_ template: ReaderTitleTemplate) -> String {
        var lines = ["<div style=\"padding:\(Int(template.topSpacing))px 0 \(Int(template.bottomSpacing))px;\">"]
        for element in template.elements {
            var style = ["text-align:\(alignName(element.align))", "margin:\(trim(element.marginTop))px 0 \(trim(element.marginBottom))px"]
            if element.kind.isTextual {
                style.append("font-size:\(trim(element.fontScale))em")
                style.append("font-weight:\(element.weight)")
                if element.letterSpacing != 0 { style.append("letter-spacing:\(trim(element.letterSpacing))px") }
                if let color = colorCSS(element.colorHex) { style.append("color:\(color)") }
                if element.italic { style.append("font-style:italic") }
                if element.underline { style.append("text-decoration:underline") }
                if !element.shadow.isEmpty { style.append("text-shadow:\(element.shadow)") }
                if element.leadingBar { style.append("border-left:3px solid currentColor") }
                style.append("font-family:\(element.kind == .chapterNumber ? "章节数字体" : "章节名字体")")
            } else {
                style.append("width:\(trim(element.width))px")
                style.append("height:\(trim(element.height))px")
                if element.cornerRadius > 0 { style.append("border-radius:\(trim(element.cornerRadius))px") }
                if let color = colorCSS(element.kind == .block ? element.backgroundHex : element.colorHex) {
                    style.append("background-color:\(color)")
                }
            }
            if element.opacity < 1 { style.append("opacity:\(trim(element.opacity))") }
            if element.hidden { style.append("display:none") }
            let attributes = "data-qr-id=\"\(element.id)\" data-qr-type=\"\(element.kind.htmlType)\" style=\"\(style.joined(separator: "; "));\""
            switch element.kind {
            case .chapterNumber: lines.append("  <p \(attributes)>章节数</p>")
            case .chapterName: lines.append("  <h2 \(attributes)>章节名</h2>")
            case .text: lines.append("  <div \(attributes)>\(escape(element.text))</div>")
            case .image: lines.append("  <img \(attributes) src=\"\(escape(element.imageName))\">")
            default: lines.append("  <div \(attributes)></div>")
            }
        }
        lines.append("</div>")
        return lines.joined(separator: "\n")
    }

    private static func trim(_ value: Double) -> String {
        let rounded = (value * 1000).rounded() / 1000
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func unescape(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: 读回

    /// 解析 CSS 规则：选择器 → 属性表。
    static func parseRules(_ css: String) -> [(selector: String, properties: [String: String])] {
        var result: [(selector: String, properties: [String: String])] = []
        let stripped = css.replacingOccurrences(of: "/\\*[\\s\\S]*?\\*/", with: "", options: .regularExpression)
        guard let expression = try? NSRegularExpression(pattern: "([^{}]+)\\{([^{}]*)\\}") else { return [] }
        let ns = stripped as NSString
        for match in expression.matches(in: stripped, range: NSRange(location: 0, length: ns.length)) {
            let selector = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            result.append((selector: selector, properties: parseDeclarations(ns.substring(with: match.range(at: 2)))))
        }
        return result
    }

    static func parseDeclarations(_ text: String) -> [String: String] {
        var properties: [String: String] = [:]
        for declaration in text.split(separator: ";") {
            let parts = declaration.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            properties[parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] =
                parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return properties
    }

    private static func number(_ text: String?) -> Double? {
        guard var text = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !text.isEmpty else { return nil }
        for unit in ["px", "pt", "em", "rem", "%"] where text.hasSuffix(unit) { text.removeLast(unit.count) }
        return Double(text.trimmingCharacters(in: .whitespaces))
    }

    /// 把 CSS 属性写回元素（只认识的属性生效，其它忽略）。
    static func apply(_ properties: [String: String], to element: inout ReaderTitleElement, bodySize: Double = 20) {
        if let value = properties["text-align"]?.lowercased() {
            element.align = value.hasPrefix("left") || value == "start" ? 0 : (value.hasPrefix("right") || value == "end" ? 2 : 1)
        }
        if let raw = properties["font-size"], let value = number(raw) {
            element.fontScale = raw.contains("em") ? value : (raw.contains("%") ? value / 100 : value / bodySize)
        }
        if let raw = properties["font-weight"] {
            element.weight = raw == "bold" ? 700 : (raw == "normal" ? 400 : Int(number(raw) ?? Double(element.weight)))
        }
        if let raw = properties["font-style"] { element.italic = raw.contains("italic") }
        if let value = number(properties["letter-spacing"]) { element.letterSpacing = value }
        if let raw = properties["color"], let color = parseColor(raw) { element.colorHex = color.readerHex }
        if let value = number(properties["opacity"]) { element.opacity = min(max(value, 0), 1) }
        if let raw = properties["margin"] {
            let values = raw.split(separator: " ").compactMap { number(String($0)) }
            if values.count == 1 { element.marginTop = values[0]; element.marginBottom = values[0] }
            if values.count >= 3 { element.marginTop = values[0]; element.marginBottom = values[2] }
            if values.count == 2 { element.marginTop = values[0]; element.marginBottom = values[0] }
        }
        if let value = number(properties["margin-top"]) { element.marginTop = value }
        if let value = number(properties["margin-bottom"]) { element.marginBottom = value }
        if let raw = properties["text-decoration"] { element.underline = raw.contains("underline") }
        if let raw = properties["-webkit-text-stroke"] {
            let pieces = raw.split(separator: " ", maxSplits: 1)
            element.strokeWidth = number(pieces.first.map(String.init)) ?? 0
            if pieces.count > 1, let color = parseColor(String(pieces[1])) { element.strokeHex = "#" + color.readerHex }
        }
        if let raw = properties["text-shadow"] { element.shadow = raw == "none" ? "" : raw }
        if let raw = properties["border-left"] { element.leadingBar = !raw.contains("none") && !raw.hasPrefix("0") }
        if let value = number(properties["width"]), !(properties["width"] ?? "").contains("%") { element.width = value }
        if let value = number(properties["height"]), properties["height"] != "auto" { element.height = value }
        if let value = number(properties["border-radius"]) { element.cornerRadius = value }
        if let raw = properties["background-color"] ?? properties["background"], let color = parseColor(raw) {
            if element.kind == .block { element.backgroundHex = color.readerHex } else if !element.kind.isTextual { element.colorHex = color.readerHex }
        }
        if let raw = properties["display"] { element.hidden = raw.contains("none") }
    }

    /// 从 HTML（可带 <style>）和单独的 CSS 读回模板。认识 data-qr-type / data-qr-id，
    /// 其它标签按内容推断：文字里有「章节名」「章节数」「原始标题」占位符的是对应元素，<hr> 是线条，<img> 是图片。
    static func parse(html: String, css: String = "", base: ReaderTitleTemplate) -> ReaderTitleTemplate? {
        var styleText = css
        if let expression = try? NSRegularExpression(pattern: "<style[^>]*>([\\s\\S]*?)</style>", options: [.caseInsensitive]) {
            let ns = html as NSString
            for match in expression.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
                styleText += "\n" + ns.substring(with: match.range(at: 1))
            }
        }
        let rules = parseRules(styleText)
        let body = html.replacingOccurrences(of: "<style[^>]*>[\\s\\S]*?</style>", with: "", options: [.regularExpression, .caseInsensitive])
        guard let tagExpression = try? NSRegularExpression(
            pattern: "<(p|h[1-6]|div|span|img|hr)\\b([^>]*?)(/?)>(?:([^<]*)</\\1>)?",
            options: [.caseInsensitive]
        ) else { return nil }
        let ns = body as NSString
        var elements: [ReaderTitleElement] = []
        var canvas = base
        for match in tagExpression.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: match.range(at: 1)).lowercased()
            let attributeText = ns.substring(with: match.range(at: 2))
            let inner = match.range(at: 4).location == NSNotFound ? "" : unescape(ns.substring(with: match.range(at: 4)))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let attributes = parseAttributes(attributeText)
            let classes = (attributes["class"] ?? "").split(separator: " ").map(String.init)
            if classes.contains("qr-title-canvas") || (tag == "div" && inner.isEmpty && attributes["data-qr-type"] == nil
                                                        && elements.isEmpty && attributes["style"] != nil
                                                        && match.range(at: 4).location == NSNotFound) {
                // 外层容器：读上下内边距当作上方间距 / 与正文间距。
                var properties = parseDeclarations(attributes["style"] ?? "")
                for rule in rules where rule.selector.contains("qr-title-canvas") { properties.merge(rule.properties) { $1 } }
                if let raw = properties["padding"] {
                    let values = raw.split(separator: " ").compactMap { number(String($0)) }
                    if let first = values.first { canvas.topSpacing = first; canvas.bottomSpacing = values.count >= 3 ? values[2] : first }
                }
                if let value = number(properties["padding-top"]) { canvas.topSpacing = value }
                if let value = number(properties["padding-bottom"]) { canvas.bottomSpacing = value }
                if let value = number(properties["height"]) { canvas.canvasHeight = value }
                continue
            }
            let kind: ReaderTitleElementKind
            if let type = attributes["data-qr-type"], let known = ReaderTitleElementKind.allCases.first(where: { $0.htmlType == type }) {
                kind = known
            } else if tag == "img" {
                kind = .image
            } else if tag == "hr" {
                kind = .line
            } else if inner.contains("章节名") || inner.contains("原始标题") {
                kind = .chapterName
            } else if inner.contains("章节数") {
                kind = .chapterNumber
            } else if inner.isEmpty {
                kind = .block
            } else {
                kind = .text
            }
            let existingID = attributes["data-qr-id"]
            var element = base.elements.first { $0.id == existingID && $0.kind == kind } ?? ReaderTitleElement(kind: kind)
            if let existingID, !existingID.isEmpty { element.id = existingID }
            if kind == .text { element.text = inner }
            if kind == .image, let src = attributes["src"] { element.imageName = (src as NSString).lastPathComponent }
            var properties: [String: String] = [:]
            for rule in rules {
                let selectors = rule.selector.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let hit = selectors.contains { selector in
                    (existingID.map { selector.contains("data-qr-id=\"\($0)\"") || selector.contains("#\($0)") } ?? false)
                        || classes.contains { selector == "." + $0 || selector.hasSuffix(" ." + $0) }
                }
                if hit { properties.merge(rule.properties) { $1 } }
            }
            properties.merge(parseDeclarations(attributes["style"] ?? "")) { $1 }
            if tag == "h1" || tag == "h2", properties["font-weight"] == nil, existingID == nil { element.weight = 600 }
            apply(properties, to: &element)
            elements.append(element)
        }
        guard !elements.isEmpty else { return nil }
        canvas.elements = elements
        return canvas
    }

    private static func parseAttributes(_ text: String) -> [String: String] {
        var attributes: [String: String] = [:]
        guard let expression = try? NSRegularExpression(pattern: "([a-zA-Z_:][-a-zA-Z0-9_:.]*)\\s*=\\s*(\"([^\"]*)\"|'([^']*)')") else { return [:] }
        let ns = text as NSString
        for match in expression.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: match.range(at: 1)).lowercased()
            let value = match.range(at: 3).location != NSNotFound ? ns.substring(with: match.range(at: 3)) : ns.substring(with: match.range(at: 4))
            attributes[key] = value
        }
        return attributes
    }
}

// MARK: - 预览

/// 用阅读页同一套排版画出标题（设置页预览、设计器画布共用）；选中的元素画蓝色选择框。
struct ReaderTitlePreviewView: UIViewRepresentable {
    let template: ReaderTitleTemplate
    let config: ReaderTitleStyleConfig
    let sampleTitle: String
    let foreground: UIColor
    let fontSize: CGFloat
    let fontPath: String
    var selectedID: String? = nil
    var onSelect: ((String?) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        view.addGestureRecognizer(tap)
        view.layer.addSublayer(context.coordinator.selection)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let bodyFont = ReaderFontStore.font(at: fontPath, size: fontSize, weight: 0)
            ?? UIFont(name: "STSongti-SC-Regular", size: fontSize) ?? UIFont.systemFont(ofSize: fontSize)
        let renderContext = ReaderTitleRenderContext(config: config, template: template, bodyFont: bodyFont,
                                                     fontPath: fontPath, fontSize: fontSize, foreground: foreground)
        var ranges: [String: NSRange] = [:]
        let text = withUnsafeMutablePointer(to: &ranges) { pointer in
            ReaderTitleRenderer.attributedTitle(sampleTitle, context: renderContext, ranges: pointer)
        }
        view.attributedText = text.length > 0 ? text : NSAttributedString(string: " ")
        context.coordinator.ranges = ranges
        context.coordinator.onSelect = onSelect
        context.coordinator.selectedID = selectedID
        DispatchQueue.main.async { context.coordinator.drawSelection(in: view) }
    }

    @MainActor
    final class Coordinator: NSObject {
        var ranges: [String: NSRange] = [:]
        var selectedID: String?
        var onSelect: ((String?) -> Void)?
        let selection: CAShapeLayer = {
            let layer = CAShapeLayer()
            layer.strokeColor = UIColor.systemBlue.cgColor
            layer.fillColor = UIColor.systemBlue.withAlphaComponent(0.06).cgColor
            layer.lineWidth = 1.5
            return layer
        }()

        func rect(for id: String, in view: UITextView) -> CGRect? {
            guard let range = ranges[id], range.length > 0 else { return nil }
            let glyphs = view.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = view.layoutManager.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
            rect.origin.x = view.textContainerInset.left
            rect.size.width = view.bounds.width - view.textContainerInset.left - view.textContainerInset.right
            rect.origin.y += view.textContainerInset.top
            return rect.insetBy(dx: -4, dy: -2)
        }

        func drawSelection(in view: UITextView) {
            guard let selectedID, let rect = rect(for: selectedID, in: view) else {
                selection.path = nil
                return
            }
            let path = UIBezierPath(rect: rect)
            for point in [CGPoint(x: rect.minX, y: rect.midY), CGPoint(x: rect.maxX, y: rect.midY),
                          CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.midX, y: rect.maxY),
                          CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                          CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)] {
                path.append(UIBezierPath(ovalIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)))
            }
            selection.frame = view.bounds
            selection.path = path.cgPath
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? UITextView else { return }
            let point = gesture.location(in: view)
            let hit = ranges.keys.first { id in rect(for: id, in: view)?.contains(point) == true }
            onSelect?(hit)
        }
    }
}

// MARK: - 设置页

/// 「章节标题样式」：参考应用 1:1；关闭「高级 CSS 样式」时保留原来的简单样式（位置、字号、加粗、颜色、间距）。
struct ReaderTitleStyleSection: View {
    let foregroundLight: UIColor
    let backgroundLight: UIColor
    let foregroundDark: UIColor
    let backgroundDark: UIColor
    /// 当前阅读主题是深色：预览默认停在深色。
    let currentIsDark: Bool

    @ThemePalette private var palette
    @AppStorage("titleMode") private var titleMode = 0
    @AppStorage("titleSize") private var titleSize = 0.0
    @AppStorage("titleTopSpacing") private var titleTopSpacing = 0.0
    @AppStorage("titleBottomSpacing") private var titleBottomSpacing = 0.0
    @AppStorage("titleColorHex") private var titleColorHex = ""
    @AppStorage("titleBold") private var titleBold = true
    @AppStorage("textSize") private var fontSize = 20.0
    @AppStorage("textFont") private var fontPath = ""
    @AppStorage(ReaderTitleStyleStore.revisionKey) private var revision = 0

    @State private var config = ReaderTitleStyleStore.load()
    @State private var editingDark: Bool? = nil
    @State private var showsDesigner = false
    @State private var showsTemplateEditor = false
    @State private var showsRegexEditor = false
    @State private var showsSavePreset = false
    @State private var newPresetName = ""
    @State private var showsImporter = false
    @State private var exportURL: URL? = nil
    @State private var message: String? = nil
    @State private var confirmsReset = false

    private var dark: Bool { editingDark ?? currentIsDark }
    private var template: ReaderTitleTemplate { config.template(dark: dark) }
    private var sideName: String { dark ? "深色" : "浅色" }

    private func commit(_ change: (inout ReaderTitleStyleConfig) -> Void) {
        change(&config)
        ReaderTitleStyleStore.save(config)
        revision = UserDefaults.standard.integer(forKey: ReaderTitleStyleStore.revisionKey)
    }

    private func editTemplate(_ change: (inout ReaderTitleTemplate) -> Void) {
        commit { value in
            var current = value.template(dark: dark)
            change(&current)
            value.setTemplate(current, dark: dark)
        }
    }

    var body: some View {
        Group {
            AppearanceGroup("章节标题样式", prominent: true) {
                AppearanceToggleRow(title: "显示章节标题", isOn: Binding(
                    get: { titleMode != 2 },
                    set: { titleMode = $0 ? (config.advanced ? 1 : 0) : 2 }
                ))
                AppearanceToggleRow(title: "高级 CSS 样式", isOn: Binding(
                    get: { config.advanced },
                    set: { value in commit { $0.advanced = value } }
                ))
                ReaderSettingsFootnote(text: config.advanced
                    ? "开启后用预设、可视化设计器和 HTML / CSS 模板排版标题，浅色、深色各一套。"
                    : "关闭时使用简单样式：标题位置、字号、加粗、颜色和上下间距。")
            }
            if config.advanced {
                advancedBody
            } else {
                legacyBody
            }
        }
        .onAppear { config = ReaderTitleStyleStore.load() }
        .onChange(of: revision) { _ in config = ReaderTitleStyleStore.load() }
        .fullScreenCover(isPresented: $showsDesigner) {
            ReaderTitleDesignerView(
                template: template, config: config, dark: dark,
                foreground: dark ? foregroundDark : foregroundLight,
                background: dark ? backgroundDark : backgroundLight,
                fontSize: CGFloat(fontSize), fontPath: fontPath
            ) { updated in
                editTemplate { $0 = updated }
                commit { $0.presetID = "" }
            }
        }
        .sheet(isPresented: $showsTemplateEditor) {
            ReaderTitleTemplateEditor(title: "编辑模板", initial: ReaderTitleCSS.template(template)) { html in
                guard let parsed = ReaderTitleCSS.parse(html: html, base: template) else {
                    message = "模板里没有找到可以显示的元素，未应用。"
                    return
                }
                editTemplate { $0 = parsed }
                commit { $0.presetID = "" }
                message = "已应用\(sideName)模板"
            }
        }
        .sheet(isPresented: $showsRegexEditor) {
            ReaderTitleRegexEditor(regex: config.numberRegex) { value in
                commit { $0.numberRegex = value.isEmpty ? ReaderTitleStyleConfig.defaultRegex : value }
            }
        }
        .sheet(isPresented: $showsSavePreset) {
            ReaderTitlePresetNameSheet(name: $newPresetName) { name in
                commit { value in
                    let item = ReaderTitleMyPreset(name: name, light: value.light, dark: value.dark)
                    value.myPresets.append(item)
                }
                showsSavePreset = false
                message = "已保存「\(name)」"
            } onCancel: { showsSavePreset = false }
            .readingPresentationDetents([.medium])
        }
        .systemShare(url: $exportURL)
        .systemFilePicker(isPresented: $showsImporter, types: ThemeFileCodec.importTypes + [.text]) { urls in
            guard let url = urls.first else { return }
            importStyle(from: url)
        }
        .confirmationDialog("恢复官方默认？", isPresented: $confirmsReset, titleVisibility: .visible) {
            Button("恢复官方默认", role: .destructive) {
                let presets = config.myPresets
                commit { value in
                    value = ReaderTitleStyleConfig()
                    value.myPresets = presets
                }
                message = "已恢复官方默认（简约居中）"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("浅色和深色模板、字体和提取正则都恢复为官方默认；我的预设保留。")
        }
    }

    private func importStyle(from url: URL) {
            do {
                var updated = config
                try ReaderTitleStyleStore.importFile(url, into: &updated)
                commit { $0 = updated }
                message = "已导入样式文件"
            } catch let error as ThemeFileCodec.CodecError {
                message = error.localizedDescription
            } catch {
                message = "无法读取这个样式文件。"
            }
    }

    // MARK: 高级

    @ViewBuilder private var advancedBody: some View {
        AppearanceGroup("选择预设", prominent: true) {
            ForEach(ReaderTitlePresets.all) { preset in
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    commit { value in
                        value.presetID = preset.id
                        value.light = preset.template
                        value.dark = preset.template
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: preset.icon)
                            .font(.system(size: 15))
                            .foregroundStyle(palette.secondary)
                            .frame(width: 24)
                        Text(preset.name).foregroundStyle(palette.primary)
                        Spacer()
                        if config.presetID == preset.id {
                            Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(palette.accent)
                        }
                    }
                    // 和其它设置行一样放在主题卡片（玻璃 / 透明 / 系统）上，以前是裸露的一行行文字。
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .background { ThemeCardSurface(radius: 14) }
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reader.titleStyle.preset.\(preset.id)")
            }
            ReaderSettingsFootnote(text: "自动适配浅色和深色。选好后可继续微调。")
        }
        AppearanceGroup("我的预设", prominent: true) {
            if config.myPresets.isEmpty {
                ReaderSettingsFootnote(text: "调好后点「存为我的预设」保存")
            } else {
                ForEach(config.myPresets) { preset in
                    Button {
                        commit { value in
                            value.light = preset.light
                            value.dark = preset.dark
                            value.presetID = ""
                        }
                        message = "已使用「\(preset.name)」"
                    } label: {
                        AppearanceRowLabel(title: preset.name, icon: "star")
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            commit { $0.myPresets.removeAll { $0.id == preset.id } }
                        } label: { Label("删除", systemImage: "trash") }
                    }
                }
                ReaderSettingsFootnote(text: "轻点使用；长按可删除。")
            }
        }
        AppearanceGroup("预览", prominent: true) {
            AppearanceSegmentedCard(options: [(false, "浅色"), (true, "深色")], selection: Binding(
                get: { dark },
                set: { editingDark = $0 }
            ))
            ReaderTitlePreviewView(template: template, config: config, sampleTitle: "第一章 江湖夜雨",
                                   foreground: dark ? foregroundDark : foregroundLight,
                                   fontSize: CGFloat(fontSize), fontPath: fontPath)
                .frame(height: previewHeight)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(uiColor: dark ? backgroundDark : backgroundLight)))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.secondary.opacity(0.15), lineWidth: 0.75))
                .padding(12)
                .background { ThemeCardSurface(radius: 14) }
                .allowsHitTesting(false)
            ReaderSettingsFootnote(text: "切换浅色 / 深色查看和微调对应模板。")
        }
        AppearanceGroup("布局（\(sideName)）", prominent: true) {
            AppearanceSliderRow(title: "上方间距", value: Binding(
                get: { template.topSpacing }, set: { value in editTemplate { $0.topSpacing = value } }
            ), range: 0...80, step: 1) { "\(Int($0))pt" }
            AppearanceSliderRow(title: "与正文间距", value: Binding(
                get: { template.bottomSpacing }, set: { value in editTemplate { $0.bottomSpacing = value } }
            ), range: 0...80, step: 1) { "\(Int($0))pt" }
            AppearanceToggleRow(title: "跟随阅读字体", isOn: Binding(
                get: { config.followReadingFont }, set: { value in commit { $0.followReadingFont = value } }
            ))
            fontMenu(title: "章节数字体", selection: config.numberFont) { value in commit { $0.numberFont = value } }
            fontMenu(title: "章节名字体", selection: config.nameFont) { value in commit { $0.nameFont = value } }
            Button { showsRegexEditor = true } label: {
                AppearanceRowLabel(title: "章节数提取正则", value: regexSample, chevron: true)
            }
            .buttonStyle(.plain)
        }
        AppearanceGroup("操作", prominent: true) {
            Button { showsDesigner = true } label: {
                AppearanceRowLabel(title: "打开可视化设计器", icon: "slider.horizontal.3",
                                   value: "\(Int(template.canvasHeight))pt", chevron: true)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reader.titleStyle.designer")
            Button { showsTemplateEditor = true } label: {
                AppearanceRowLabel(title: "编辑 \(sideName) 模板", icon: "chevron.left.forwardslash.chevron.right",
                                   value: "\(ReaderTitleCSS.template(template).count) 字符", chevron: true)
            }
            .buttonStyle(.plain)
            Button {
                newPresetName = ""
                showsSavePreset = true
            } label: { AppearanceRowLabel(title: "存为我的预设", icon: "square.and.arrow.down.on.square") }
            .buttonStyle(.plain)
            Button { showsImporter = true } label: { AppearanceRowLabel(title: "从文件导入样式", icon: "square.and.arrow.down") }
                .buttonStyle(.plain)
            Button { exportURL = ReaderTitleStyleStore.exportURL(config) } label: {
                AppearanceRowLabel(title: "导出样式文件", icon: "square.and.arrow.up")
            }
            .buttonStyle(.plain)
            Button { confirmsReset = true } label: { AppearanceRowLabel(title: "恢复官方默认", icon: "arrow.counterclockwise") }
                .buttonStyle(.plain)
            if let message {
                ReaderSettingsFootnote(text: message)
            }
        }
    }

    private var previewHeight: CGFloat {
        let bodyFont = UIFont.systemFont(ofSize: CGFloat(fontSize))
        let context = ReaderTitleRenderContext(config: config, template: template, bodyFont: bodyFont, fontPath: fontPath,
                                               fontSize: CGFloat(fontSize), foreground: .black)
        let text = ReaderTitleRenderer.attributedTitle("第一章 江湖夜雨", context: context)
        let bounds = text.boundingRect(with: CGSize(width: 300, height: 2000), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return min(max(ceil(bounds.height) + 12, 60), 320)
    }

    private var regexSample: String {
        let parts = ReaderTitleRenderer.split("第一章 江湖夜雨", regex: config.numberRegex)
        return parts.number.isEmpty ? parts.name : "「\(parts.number)」\(parts.name)"
    }

    private func fontTitle(_ value: String) -> String {
        switch value {
        case "system", "": "系统字体"
        case "serif": "宋体"
        case "reading": "跟随阅读字体"
        default: (value as NSString).deletingPathExtension
        }
    }

    private func fontMenu(title: String, selection: String, onSelect: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(["system", "serif", "reading"], id: \.self) { value in
                Button { onSelect(value) } label: {
                    if selection == value { Label(fontTitle(value), systemImage: "checkmark") } else { Text(fontTitle(value)) }
                }
            }
            ForEach(ReaderHighlighter.importedFonts(), id: \.self) { file in
                Button { onSelect(file) } label: {
                    if selection == file { Label(fontTitle(file), systemImage: "checkmark") } else { Text(fontTitle(file)) }
                }
            }
        } label: {
            AppearanceRowLabel(title: title, value: config.followReadingFont ? "跟随阅读字体" : fontTitle(selection), chevron: true)
        }
        .disabled(config.followReadingFont)
    }

    // MARK: 简单样式（原来的功能保留）

    @ViewBuilder private var legacyBody: some View {
        AppearanceGroup("简单样式", prominent: true) {
            AppearanceSegmentedCard(title: "标题位置", options: [(0, "左对齐"), (1, "居中")], selection: Binding(
                get: { titleMode == 1 ? 1 : 0 }, set: { titleMode = $0 }
            ))
            .disabled(titleMode == 2)
            AppearanceSliderRow(title: "标题字号增量", value: $titleSize, range: -10...30, step: 1) { String(format: "%+.0f", $0) }
            AppearanceToggleRow(title: "标题加粗", isOn: $titleBold)
            AppearanceColorRow(title: "标题颜色", hex: titleColorHex.isEmpty ? foregroundLight.readerHex : titleColorHex) { hex in
                titleColorHex = hex
            }
            if !titleColorHex.isEmpty {
                Button { titleColorHex = "" } label: {
                    AppearanceRowLabel(title: "标题颜色跟随正文", icon: "arrow.uturn.backward")
                }
                .buttonStyle(.plain)
            }
            AppearanceSliderRow(title: "标题上间距", value: $titleTopSpacing, range: 0...100, step: 1) { "\(Int($0))" }
            AppearanceSliderRow(title: "标题下间距", value: $titleBottomSpacing, range: 0...100, step: 1) { "\(Int($0))" }
        }
    }
}

// MARK: - 小页面

struct ReaderTitlePresetNameSheet: View {
    @Binding var name: String
    let onSave: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        ReadingNavigationStack {
            Form {
                TextField("预设名称", text: $name).themedFormRows()
            }
            .themedFormPage()
            .navigationTitle("存为我的预设")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave(trimmed.isEmpty ? "我的标题样式" : trimmed)
                    }
                }
            }
        }
    }
}

/// 章节数提取正则：改完实时看拆分结果。
struct ReaderTitleRegexEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var regex: String
    @State private var sample = "第一章 江湖夜雨"
    let onSave: (String) -> Void

    init(regex: String, onSave: @escaping (String) -> Void) {
        _regex = State(initialValue: regex)
        self.onSave = onSave
    }

    private var result: (number: String, name: String) { ReaderTitleRenderer.split(sample, regex: regex) }
    private var isValid: Bool { (try? NSRegularExpression(pattern: regex)) != nil }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    TextEditor(text: $regex)
                        .font(.system(size: 13, design: .monospaced))
                        .frame(minHeight: 100)
                        .disableAutocorrection(true)
                        .textInputAutocapitalization(.never)
                        .readingScrollContentBackgroundHidden()
                        .themedFormRows()
                } header: { Text("正则") } footer: {
                    Text(isValid ? "第一个括号是章节数，第二个括号是章节名。" : "正则写法有误。")
                }
                Section("试一试") {
                    TextField("示例标题", text: $sample).themedFormRows()
                    LabeledRow(title: "章节数", value: result.number.isEmpty ? "（无）" : result.number).themedFormRows()
                    LabeledRow(title: "章节名", value: result.name).themedFormRows()
                }
                Section {
                    Button("恢复默认正则") { regex = ReaderTitleStyleConfig.defaultRegex }.themedFormRows()
                }
            }
            .themedFormPage()
            .navigationTitle("章节数提取正则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { onSave(regex); dismiss() }.disabled(!isValid)
                }
            }
        }
    }

    private struct LabeledRow: View {
        let title: String
        let value: String
        var body: some View {
            HStack {
                Text(title)
                Spacer()
                Text(value).foregroundStyle(.secondary)
            }
        }
    }
}


/// 选样式文件（JSON）。不用 fileImporter：同一个设置页里已经有一个 fileImporter，旧系统上两个会互相抢。
struct ReaderTitleDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: ThemeFileCodec.importTypes + [.text], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL?) -> Void
        init(onPick: @escaping (URL?) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onPick(urls.first) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onPick(nil) }
    }
}

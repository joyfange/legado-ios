import SwiftUI
import UIKit

// MARK: - 页眉页脚组件（参考应用 1:1）
//
// 页眉页脚由一个个「组件」组成（书名、章节名、进度、时间、电量……），每个组件可以拖到页眉或页脚的任意位置。
// 章节首页和正文页各有一套布局。在阅读页「大小 → 页眉页脚」进入原地编辑：
// 中间的浮动工具条切换「首页 / 正文」、添加组件、退出编辑；轻点组件出现编辑 / 删除按钮，按住拖动摆放。

enum ReaderTipKind: String, Codable, CaseIterable, Identifiable {
    case bookName, chapterTitle, chapterShort
    case chapterProgress, chapterProgressText, totalProgress, progressBar
    case chapterIndex, chapterIndexShort
    case time, timeSeconds, date, customDate, weekday
    case battery, batteryIcon, batteryIconNumber, batteryBar
    case readingTime, remainingTime
    case customText

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bookName: "书名"
        case .chapterTitle: "章节名"
        case .chapterShort: "章节名(简短)"
        case .chapterProgress: "本章进度"
        case .chapterProgressText: "本章进度(文字)"
        case .totalProgress: "总进度"
        case .progressBar: "进度条"
        case .chapterIndex: "章节数"
        case .chapterIndexShort: "章节(简短)"
        case .time: "当前时间"
        case .timeSeconds: "时间(含秒)"
        case .date: "当前日期"
        case .customDate: "自定义日期格式"
        case .weekday: "星期"
        case .battery: "电量"
        case .batteryIcon: "电量图标"
        case .batteryIconNumber: "电量图标(数字)"
        case .batteryBar: "电量条"
        case .readingTime: "阅读时长"
        case .remainingTime: "剩余时间"
        case .customText: "自定义文本"
        }
    }

    /// 添加组件面板里的分组（和参考应用的顺序一致）。
    static let groups: [(String, [ReaderTipKind])] = [
        ("基础", [.bookName, .chapterTitle, .chapterShort]),
        ("进度", [.chapterProgress, .chapterProgressText, .totalProgress, .progressBar]),
        ("章节", [.chapterIndex, .chapterIndexShort]),
        ("时间", [.time, .timeSeconds, .date, .customDate, .weekday]),
        ("电量", [.battery, .batteryIcon, .batteryIconNumber, .batteryBar]),
        ("统计", [.readingTime, .remainingTime]),
        ("其他", [.customText])
    ]

    /// 需要用户填写内容的组件（自定义文本、日期格式）。
    var isEditable: Bool { self == .customText || self == .customDate }
}

struct ReaderTipComponent: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var kind: ReaderTipKind
    /// 0 页眉，1 页脚。
    var band: Int
    /// 组件中心在一行里的横向位置（0 最左，1 最右）。
    var x: Double
    /// 不在页眉页脚行里、自由摆放时组件中心的纵向位置（0 顶部，1 底部，相对整个阅读区域）；nil 表示在 band 那一行。
    var y: Double? = nil
    /// 自定义文本的内容 / 自定义日期的格式。
    var text: String = ""
}

struct ReaderTipLayout: Codable, Equatable {
    var firstPage: [ReaderTipComponent]
    var body: [ReaderTipComponent]
    /// 关掉时用原来的「页眉左 / 中 / 右」固定位置。
    var enabled = true

    func components(firstPage isFirst: Bool) -> [ReaderTipComponent] {
        isFirst ? firstPage : body
    }

    mutating func update(firstPage isFirst: Bool, _ change: (inout [ReaderTipComponent]) -> Void) {
        if isFirst { change(&firstPage) } else { change(&body) }
    }
}

enum ReaderTipLayoutStore {
    static let key = "readerTipLayout.v1"
    static let revisionKey = "readerTipLayout.revision"

    static func load() -> ReaderTipLayout {
        if let data = UserDefaults.standard.data(forKey: key),
           let layout = try? JSONDecoder().decode(ReaderTipLayout.self, from: data) {
            return layout
        }
        let migrated = migratedFromSlots()
        return ReaderTipLayout(firstPage: migrated, body: migrated)
    }

    static func save(_ layout: ReaderTipLayout) {
        guard let data = try? JSONEncoder().encode(layout) else { return }
        UserDefaults.standard.set(data, forKey: key)
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: revisionKey) &+ 1, forKey: revisionKey)
    }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: revisionKey) &+ 1, forKey: revisionKey)
    }

    /// 第一次使用时，把原来「页眉左 / 中 / 右、页脚左 / 中 / 右」的选择换成组件，看起来和以前一样。
    static func migratedFromSlots() -> [ReaderTipComponent] {
        let defaults = UserDefaults.standard
        func slot(_ key: String, _ fallback: Int) -> Int {
            defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key)
        }
        let slots: [(Int, Int, Double)] = [
            (slot("tipHeaderLeft", 2), 0, 0.04), (slot("tipHeaderMiddle", 0), 0, 0.5), (slot("tipHeaderRight", 3), 0, 0.96),
            (slot("tipFooterLeft", 1), 1, 0.04), (slot("tipFooterMiddle", 0), 1, 0.5), (slot("tipFooterRight", 6), 1, 0.96)
        ]
        var result: [ReaderTipComponent] = []
        for (value, band, x) in slots {
            let kinds: [ReaderTipKind] = switch value {
            case 1: [.chapterTitle]
            case 2: [.time]
            case 3: [.batteryIcon]
            case 4: [.chapterProgressText]
            case 5: [.totalProgress]
            case 6: [.chapterProgressText, .totalProgress]
            case 7: [.bookName]
            case 8: [.time, .batteryIcon]
            case 9: [.time, .battery]
            case 10: [.battery]
            case 11: [.chapterIndex]
            default: []
            }
            // 一个位置原来显示两项时，两项按原来的先后顺序从左到右并排（右侧位置往左展开，中间位置向两边展开）；
            // 真正的间距由 ReaderTipBandLayout 按组件宽度推开，不会叠在一起。
            for (offset, kind) in kinds.enumerated() {
                let step = 0.16
                let position: Double
                if x > 0.5 + 0.01 {
                    position = x - Double(kinds.count - 1 - offset) * step
                } else if x < 0.5 - 0.01 {
                    position = x + Double(offset) * step
                } else {
                    position = x + (Double(offset) - Double(kinds.count - 1) / 2) * step
                }
                result.append(ReaderTipComponent(kind: kind, band: band, x: min(max(position, 0), 1)))
            }
        }
        return result
    }
}

/// 组件显示需要的阅读状态。
struct ReaderTipValues {
    var bookName: String
    var chapterTitle: String
    var page: Int
    var totalPages: Int
    var chapterNumber: Int
    var chapterCount: Int
    var chapterFraction: Double
    var totalFraction: Double
    var date: Date
    var battery: Int
    var readingSeconds: Int

    func text(_ component: ReaderTipComponent) -> String {
        switch component.kind {
        case .bookName: return Self.capped(bookName)
        case .chapterTitle: return Self.capped(chapterTitle)
        case .chapterShort: return Self.capped(Self.shortChapter(chapterTitle))
        case .chapterProgress: return String(format: "%.1f%%", chapterFraction * 100)
        case .chapterProgressText: return "第\(page)页/共\(max(totalPages, 1))页"
        case .totalProgress: return String(format: "%.1f%%", totalFraction * 100)
        case .progressBar: return ""
        case .chapterIndex: return "第\(chapterNumber)章/共\(chapterCount)章"
        case .chapterIndexShort: return "\(chapterNumber)/\(chapterCount)"
        case .time: return Self.format(date, "HH:mm")
        case .timeSeconds: return Self.format(date, "HH:mm:ss")
        case .date: return Self.format(date, "M月d日")
        case .customDate:
            let pattern = component.text.trimmingCharacters(in: .whitespaces)
            return Self.format(date, pattern.isEmpty ? "yyyy-MM-dd" : pattern)
        case .weekday: return Self.format(date, "EEEE")
        case .battery: return "\(battery)%"
        case .batteryIcon, .batteryBar: return ""
        case .batteryIconNumber: return "\(battery)"
        case .readingTime:
            let minutes = readingSeconds / 60
            return minutes < 60 ? "已读\(minutes)分钟" : "已读\(minutes / 60)小时\(minutes % 60)分"
        case .remainingTime:
            // 按本章剩余页数估算（每页约 40 秒）。
            let pages = max(totalPages - page, 0)
            let minutes = Int((Double(pages) * 40 / 60).rounded(.up))
            return pages == 0 ? "本章将读完" : "本章剩余约\(max(minutes, 1))分钟"
        case .customText: return component.text.isEmpty ? "自定义文本" : component.text
        }
    }

    /// 组件按自身宽度摆放，太长的书名 / 章节名截短，免得盖住同一行的其它组件。
    static func capped(_ text: String, limit: Int = 18) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    /// 页眉页脚每次刷新都会用到，编译一次复用（之前每次重绘都重新编译正则）。
    nonisolated(unsafe) private static let shortChapterRegex = try? NSRegularExpression(
        pattern: "^\\s*(第[\\d零一二三四五六七八九十百千万〇两]+[章节回卷集部篇]|Chapter\\s*\\d+|\\d+[.、])\\s*",
        options: [.caseInsensitive])

    /// 「第二章 木鸢」→「木鸢」；拆不出来时原样返回。
    static func shortChapter(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = shortChapterRegex else { return trimmed }
        let ns = trimmed as NSString
        let stripped = regex.stringByReplacingMatches(in: trimmed, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            .trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty ? trimmed : stripped
    }

    nonisolated(unsafe) private static let formatters = NSCache<NSString, DateFormatter>()

    static func format(_ date: Date, _ pattern: String) -> String {
        let key = pattern as NSString
        let formatter: DateFormatter
        if let cached = formatters.object(forKey: key) {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = pattern
            formatters.setObject(formatter, forKey: key)
        }
        return formatter.string(from: date)
    }
}

/// 一个组件的样子。
struct ReaderTipComponentView: View {
    let component: ReaderTipComponent
    let values: ReaderTipValues
    let color: Color

    var body: some View {
        switch component.kind {
        case .progressBar:
            bar(fraction: values.totalFraction, width: 64, height: 3)
        case .batteryBar:
            bar(fraction: Double(values.battery) / 100, width: 36, height: 4)
        case .batteryIcon:
            batteryIcon(number: false)
        case .batteryIconNumber:
            batteryIcon(number: true)
        default:
            Text(values.text(component))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func bar(fraction: Double, width: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(color.opacity(0.22))
            Capsule().fill(color.opacity(0.8)).frame(width: width * min(max(fraction, 0), 1))
        }
        .frame(width: width, height: height)
        .padding(.vertical, 5)
    }

    private func batteryIcon(number: Bool) -> some View {
        let level = min(max(Double(values.battery) / 100, 0), 1)
        return HStack(spacing: 1) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .strokeBorder(color.opacity(0.75), lineWidth: 1)
                RoundedRectangle(cornerRadius: 1.2, style: .continuous)
                    .fill(color.opacity(number ? 0.25 : 0.75))
                    .frame(width: max(1.5, 17 * level))
                    .padding(1.5)
                if number {
                    Text("\(values.battery)")
                        .font(.system(size: 7.5, weight: .semibold).monospacedDigit())
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(width: 22, height: 11)
            RoundedRectangle(cornerRadius: 1).fill(color.opacity(0.75)).frame(width: 1.5, height: 4)
        }
        .accessibilityLabel("电量 \(values.battery)%")
    }
}

/// 页眉 / 页脚一行里组件的摆放（文字阅读页和 EPUB 引擎共用）。
///
/// 以前每个组件各自按「中心在一行里的横向比例」独立摆放、互不避让：同一个位置原来显示两项（如「页数及进度」）
/// 或章节名很长时，右侧的「第1页/共8页」和「0.4%」会画到一起。现在先量出每个组件的宽度，
/// 按横向比例排好顺序后从左到右、再从右到左推开，保证组件之间至少隔 `spacing`；
/// 一行放不下时先截短书名 / 章节名这类可截短的文字，仍放不下再按比例压缩。
@MainActor
enum ReaderTipBandLayout {
    struct Item {
        var x: Double
        var width: CGFloat
        var shrinkable: Bool
    }

    static let minimumShrunkWidth: CGFloat = 28

    /// 返回每个组件（与输入顺序一致）的起点和宽度，都在 0…total 之内且互不重叠。
    static func resolve(_ items: [Item], total: CGFloat, spacing: CGFloat = 10) -> [(leading: CGFloat, width: CGFloat)] {
        guard !items.isEmpty, total > 0 else { return items.map { _ in (0, 0) } }
        var widths = items.map { min(max($0.width, 0), total) }
        let gaps = spacing * CGFloat(max(items.count - 1, 0))
        let available = max(total - gaps, 0)
        var sum = widths.reduce(0, +)
        if sum > available {
            // 先截短可截短的文字（从最宽的开始，压到同一个上限）。
            let fixed = items.indices.filter { !items[$0].shrinkable }.reduce(CGFloat(0)) { $0 + widths[$1] }
            let flexible = items.indices.filter { items[$0].shrinkable }
            if !flexible.isEmpty {
                let budget = max(available - fixed, minimumShrunkWidth * CGFloat(flexible.count))
                var cap = flexible.map { widths[$0] }.max() ?? 0
                var low: CGFloat = minimumShrunkWidth
                var high = cap
                for _ in 0..<24 {
                    cap = (low + high) / 2
                    let used = flexible.reduce(CGFloat(0)) { $0 + min(widths[$1], cap) }
                    if used > budget { high = cap } else { low = cap }
                }
                cap = low
                for index in flexible { widths[index] = min(widths[index], cap) }
            }
            sum = widths.reduce(0, +)
            if sum > available, sum > 0 {
                let factor = available / sum
                widths = widths.map { $0 * factor }
            }
        }
        let order = items.indices.sorted { items[$0].x == items[$1].x ? $0 < $1 : items[$0].x < items[$1].x }
        var leading = [CGFloat](repeating: 0, count: items.count)
        var end: CGFloat = -spacing
        for index in order {
            let w = widths[index]
            let desired = min(max(CGFloat(items[index].x) * total - w / 2, 0), max(total - w, 0))
            leading[index] = max(desired, end + spacing)
            end = leading[index] + w
        }
        var limit = total
        for index in order.reversed() {
            leading[index] = min(leading[index], limit - widths[index])
            limit = leading[index] - spacing
        }
        end = -spacing
        for index in order {
            leading[index] = max(leading[index], end + spacing, 0)
            end = leading[index] + widths[index]
        }
        return items.indices.map { (leading[$0], widths[$0]) }
    }

    /// 组件自身的宽度（文字按页眉页脚字体量；图标是固定大小）。
    static func naturalWidth(_ component: ReaderTipComponent, values: ReaderTipValues, font: UIFont) -> CGFloat {
        switch component.kind {
        case .progressBar: return 64
        case .batteryBar: return 36
        case .batteryIcon, .batteryIconNumber: return 25
        default:
            let text = values.text(component) as NSString
            return ceil(text.size(withAttributes: [.font: font]).width) + 2
        }
    }

    static func isShrinkable(_ kind: ReaderTipKind) -> Bool {
        switch kind {
        case .bookName, .chapterTitle, .chapterShort, .customText, .customDate, .weekday, .readingTime, .remainingTime, .chapterIndex:
            return true
        default:
            return false
        }
    }

    struct Placement: Identifiable {
        var component: ReaderTipComponent
        var leading: CGFloat
        var width: CGFloat
        var id: String { component.id }
    }

    /// 一行里组件的摆放结果。
    static func place(_ components: [ReaderTipComponent], values: ReaderTipValues, font: UIFont,
                      total: CGFloat) -> [Placement] {
        let items = components.map {
            Item(x: $0.x, width: naturalWidth($0, values: values, font: font), shrinkable: isShrinkable($0.kind))
        }
        let frames = resolve(items, total: total)
        return components.indices.map { Placement(component: components[$0], leading: frames[$0].leading, width: frames[$0].width) }
    }
}

/// 页眉或页脚这一行（只显示）：按组件的横向位置摆放、互不重叠；自由摆放的组件不在这里画。
struct ReaderTipBandView: View {
    let components: [ReaderTipComponent]
    let values: ReaderTipValues
    let color: Color
    var editing = false
    let band: Int
    /// 量宽度用的字体，和 `.font(...)` 里给的页眉页脚字体一致。
    var measureFont: UIFont = .systemFont(ofSize: 12)

    var body: some View {
        // 行高和原来的页眉页脚文字一样（用一行隐藏的文字撑出高度），开关组件布局时正文区域不变。
        Text("国")
            .lineLimit(1)
            .hidden()
            .frame(maxWidth: .infinity)
            .overlay { bandContent }
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: ReaderTipBandFrameKey.self,
                                           value: [band: proxy.frame(in: .global)])
                }
            }
    }

    private var bandContent: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let placed: [ReaderTipBandLayout.Placement] = editing ? [] : ReaderTipBandLayout.place(components.filter { $0.band == band && $0.y == nil },
                                                                  values: values, font: measureFont, total: width)
            ZStack(alignment: .topLeading) {
                Color.clear.frame(width: width, height: max(proxy.size.height, 1))
                ForEach(placed) { item in
                    ReaderTipComponentView(component: item.component, values: values, color: color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: max(item.width, 1), height: max(proxy.size.height, 1), alignment: .leading)
                        .clipped()
                        .offset(x: item.leading)
                }
            }
            .frame(width: width, height: proxy.size.height, alignment: .topLeading)
        }
        .allowsHitTesting(false)
    }
}

/// 页眉 / 页脚两行在阅读区域里的位置（组件编辑画布用来把行内组件画在同一处、判断拖回行内）。
struct ReaderTipBandFrameKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// 覆盖整个阅读区域的组件层（参考应用）：
/// - 平时只画「自由摆放」的组件（可以放在页面任意位置）；
/// - 编辑时画全部组件。拖动由整块画布统一处理（按下时找手指下面的组件），
///   所以页眉、页脚、正文里的组件都能上下左右拖到任意位置，不会被翻页 / 系统手势抢走；
/// - 拖动时自动对齐：靠近别的组件的水平线（同一行）或竖线、页面中线时吸附，并画出蓝色参考线；
///   拖到页眉 / 页脚那一行时整行高亮，松手就放进这一行；
/// - 轻点组件选中，上方出现「编辑 / 删除」两个圆按钮（在画布手势之上，点起来不会被拖动抢走）。
struct ReaderTipCanvasView: View {
    static let space = "readerTipCanvas"
    /// 吸附距离（pt）。
    static let snapDistance: CGFloat = 8

    let components: [ReaderTipComponent]
    let values: ReaderTipValues
    let color: Color
    let size: CGSize
    let bandFrames: [Int: CGRect]
    var editing = false
    var selectedID: String?
    var onSelect: (String?) -> Void = { _ in }
    /// (id, x, y, band)：y 为 nil 时放回 band 那一行，x 是行内位置；否则 x / y 是整个区域里的位置。
    var onMove: (String, Double, Double?, Int) -> Void = { _, _, _, _ in }
    var onEdit: (ReaderTipComponent) -> Void = { _ in }
    var onDelete: (String) -> Void = { _ in }

    @State private var drag: DragState?
    /// 每个组件实际画出来的大小（命中判断和吸附用）。
    @State private var itemSizes: [String: CGSize] = [:]

    struct DragState: Equatable {
        var id: String
        var start: CGPoint
        var point: CGPoint
        var moved = false
        var guideX: CGFloat?
        var guideY: CGFloat?
        var band: Int?
        /// 手指没按在组件上、拖的是已选中的组件（像触控板一样相对移动）。
        var remote = false
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if editing {
                Color.black.opacity(0.08)
                    .contentShape(Rectangle())
                    .gesture(canvasGesture)
                bandHighlights
                guides
            } else {
                Color.clear
            }
            ForEach(visibleComponents) { component in
                item(component)
            }
            if editing, let id = selectedID, drag?.moved != true,
               let component = components.first(where: { $0.id == id }),
               let center = resolvedCenter(of: component) {
                let half = (itemSizes[id]?.height ?? 20) / 2
                actionButtons(component)
                    .alignmentGuide(.leading) { d in -clampX(center.x - d.width / 2, width: d.width) }
                    .alignmentGuide(.top) { d in
                        let above = center.y - half - 2 - d.height
                        return -(above >= 2 ? above : center.y + half + 2)
                    }
                    .zIndex(3)
            }
        }
        .frame(width: max(size.width, 1), height: max(size.height, 1), alignment: .topLeading)
        .onPreferenceChange(ReaderTipItemSizeKey.self) { sizes in
            Task { @MainActor in if itemSizes != sizes { itemSizes = sizes } }
        }
    }

    private var visibleComponents: [ReaderTipComponent] {
        editing ? components : components.filter { $0.y != nil }
    }

    /// 组件中心在画布里的位置（拖动中的组件跟着手指）。
    func resolvedCenter(of component: ReaderTipComponent) -> CGPoint? {
        if let drag, drag.id == component.id, drag.moved { return drag.point }
        return storedCenter(of: component)
    }

    private func storedCenter(of component: ReaderTipComponent) -> CGPoint? {
        if let y = component.y {
            return CGPoint(x: CGFloat(component.x) * size.width, y: CGFloat(y) * size.height)
        }
        guard let frame = bandFrames[component.band], frame.width > 0 else { return nil }
        return CGPoint(x: frame.minX + CGFloat(component.x) * frame.width, y: frame.midY)
    }

    private func clampX(_ leading: CGFloat, width: CGFloat) -> CGFloat {
        min(max(leading, 2), max(size.width - width - 2, 2))
    }

    private func clampY(_ top: CGFloat, height: CGFloat) -> CGFloat {
        min(max(top, 0), max(size.height - height, 0))
    }

    @ViewBuilder
    private func item(_ component: ReaderTipComponent) -> some View {
        if let center = resolvedCenter(of: component) {
            let dragging = drag?.id == component.id && drag?.moved == true
            let selected = selectedID == component.id
            ReaderTipComponentView(component: component, values: values, color: color)
                .fixedSize()
                .padding(.horizontal, editing ? 8 : 0)
                .padding(.vertical, editing ? 4 : 0)
                .background {
                    // 参考应用：编辑时每个组件是一枚浅灰小胶囊；选中 / 拖动的那个换成蓝色描边的圆角框。
                    if editing {
                        if selected || dragging {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.accentColor.opacity(dragging ? 0.16 : 0.10))
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: 1.5)
                        } else {
                            Capsule(style: .continuous)
                                .fill(Color.gray.opacity(0.18))
                        }
                    }
                }
                .animation(.easeOut(duration: 0.15), value: selected)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: ReaderTipItemSizeKey.self, value: [component.id: proxy.size])
                    }
                }
                .scaleEffect(dragging ? 1.08 : 1)
                .shadow(color: .black.opacity(dragging ? 0.18 : 0), radius: 6, y: 2)
                .alignmentGuide(.leading) { d in -clampX(center.x - d.width / 2, width: d.width) }
                .alignmentGuide(.top) { d in -clampY(center.y - d.height / 2, height: d.height) }
                .zIndex(dragging ? 2 : (selected ? 1 : 0))
                .allowsHitTesting(false)
                .accessibilityLabel(component.kind.title)
        }
    }

    // MARK: 拖动

    /// 整块画布一个手势：按下时找手指下面的组件；没移动就是轻点（选中 / 取消选中），移动了就是拖动。
    private var canvasGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if drag == nil {
                    // 先找手指下的组件；没按中但已有选中的组件，就在屏幕任意位置相对拖动它，
                    // 这样贴着屏幕最上 / 最下（系统手势区）的组件也能一次拖动，不用按准。
                    if let hit = hitComponent(at: value.startLocation), let center = storedCenter(of: hit) {
                        drag = DragState(id: hit.id, start: center, point: center)
                    } else if let id = selectedID, let selected = components.first(where: { $0.id == id }),
                              let center = storedCenter(of: selected) {
                        drag = DragState(id: id, start: center, point: center, remote: true)
                    } else {
                        return
                    }
                }
                guard var state = drag else { return }
                let distance = hypot(value.translation.width, value.translation.height)
                if !state.moved {
                    guard distance > 3 else { return }
                    state.moved = true
                    if selectedID != state.id { onSelect(state.id) }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                let raw = CGPoint(x: state.start.x + value.translation.width, y: state.start.y + value.translation.height)
                let snapped = snap(raw, id: state.id)
                if snapped.guideX != state.guideX || snapped.guideY != state.guideY || snapped.band != state.band,
                   snapped.guideX != nil || snapped.guideY != nil || snapped.band != nil {
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                state.point = snapped.point
                state.guideX = snapped.guideX
                state.guideY = snapped.guideY
                state.band = snapped.band
                drag = state
            }
            .onEnded { value in
                guard let state = drag else {
                    // 点在空白处：取消选中。
                    if hypot(value.translation.width, value.translation.height) < 6 { onSelect(nil) }
                    return
                }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if state.moved {
                        commit(state)
                    } else if state.remote {
                        onSelect(nil)
                    } else {
                        onSelect(selectedID == state.id ? nil : state.id)
                    }
                    drag = nil
                }
            }
    }

    /// 手指下面的组件（四周放宽 12pt，小组件也好按）；重叠时取离手指最近的。
    private func hitComponent(at point: CGPoint) -> ReaderTipComponent? {
        var best: (ReaderTipComponent, CGFloat)?
        for component in components {
            guard let center = storedCenter(of: component) else { continue }
            let itemSize = itemSizes[component.id] ?? CGSize(width: 44, height: 22)
            let rect = CGRect(x: center.x - itemSize.width / 2, y: center.y - itemSize.height / 2,
                              width: itemSize.width, height: itemSize.height).insetBy(dx: -16, dy: -18)
            guard rect.contains(point) else { continue }
            let distance = hypot(point.x - center.x, point.y - center.y)
            if best == nil || distance < best!.1 { best = (component, distance) }
        }
        return best?.0
    }

    /// 吸附：页眉 / 页脚行 > 别的组件的水平线（同一行）> 页面上下边距；横向吸附到别的组件的竖线和页面中线。
    private func snap(_ raw: CGPoint, id: String) -> (point: CGPoint, guideX: CGFloat?, guideY: CGFloat?, band: Int?) {
        var point = CGPoint(x: min(max(raw.x, 0), size.width), y: min(max(raw.y, 0), size.height))
        var guideX: CGFloat?
        var guideY: CGFloat?
        var band: Int?
        let others = components.filter { $0.id != id }.compactMap { storedCenter(of: $0) }

        for (index, frame) in bandFrames where frame.width > 0 {
            if frame.insetBy(dx: -4, dy: -12).contains(point) {
                point.y = frame.midY
                band = index
                break
            }
        }
        if band == nil {
            var bestY: CGFloat?
            for other in others where abs(other.y - point.y) <= Self.snapDistance {
                if bestY == nil || abs(other.y - point.y) < abs(bestY! - point.y) { bestY = other.y }
            }
            if let bestY {
                point.y = bestY
                guideY = bestY
            }
        }
        var candidatesX = others.map(\.x)
        candidatesX.append(size.width / 2)
        if let band, let frame = bandFrames[band] {
            candidatesX.append(contentsOf: [frame.minX + 1, frame.maxX - 1])
        }
        var bestX: CGFloat?
        for x in candidatesX where abs(x - point.x) <= Self.snapDistance {
            if bestX == nil || abs(x - point.x) < abs(bestX! - point.x) { bestX = x }
        }
        if let bestX {
            point.x = bestX
            guideX = bestX
        }
        return (point, guideX, guideY, band)
    }

    private func commit(_ state: DragState) {
        let point = state.point
        if let band = state.band, let frame = bandFrames[band], frame.width > 0 {
            let x = Double(min(max((point.x - frame.minX) / frame.width, 0), 1))
            onMove(state.id, x, nil, band)
            return
        }
        // 和行内组件对齐在同一条水平线上：也放进那一行（这样行高变化时还在一起）。
        for (band, frame) in bandFrames where frame.width > 0 && abs(frame.midY - point.y) < 0.5 {
            let x = Double(min(max((point.x - frame.minX) / frame.width, 0), 1))
            onMove(state.id, x, nil, band)
            return
        }
        let width = max(size.width, 1), height = max(size.height, 1)
        onMove(state.id, Double(min(max(point.x / width, 0), 1)), Double(min(max(point.y / height, 0), 1)), 0)
    }

    // MARK: 参考线

    @ViewBuilder private var bandHighlights: some View {
        ForEach(bandFrames.keys.sorted(), id: \.self) { band in
            if let frame = bandFrames[band], frame.width > 0 {
                let active = drag?.moved == true && drag?.band == band
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(active ? 0.14 : 0))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(active ? Color.accentColor : color.opacity(0.22),
                                          style: StrokeStyle(lineWidth: active ? 1.2 : 0.8, dash: active ? [] : [3, 3]))
                    }
                    .frame(width: frame.width + 8, height: frame.height + 6)
                    .offset(x: frame.minX - 4, y: frame.minY - 3)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private var guides: some View {
        if let drag, drag.moved {
            // 参考应用：拖动时始终有一条贯穿整屏的横线标出组件所在的水平线；
            // 和别的组件对齐（同一水平线）时变成实线加粗。
            let y = drag.guideY ?? drag.point.y
            let snapped = drag.guideY != nil || drag.band != nil
            Rectangle().fill(Color.accentColor.opacity(snapped ? 1 : 0.55))
                .frame(width: size.width, height: snapped ? 1.5 : 1)
                .offset(y: y - (snapped ? 0.75 : 0.5))
                .allowsHitTesting(false)
            if let x = drag.guideX {
                Rectangle().fill(Color.accentColor)
                    .frame(width: 1, height: size.height)
                    .offset(x: x - 0.5)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: 编辑 / 删除

    private func actionButtons(_ component: ReaderTipComponent) -> some View {
        HStack(spacing: 10) {
            if component.kind.isEditable {
                circleButton("pencil", tint: .accentColor, label: "编辑组件") { onEdit(component) }
            }
            circleButton("trash", tint: .red, label: "删除组件") {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                onDelete(component.id)
            }
        }
    }

    private func circleButton(_ icon: String, tint: Color, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(tint))
                .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// 画布里每个组件画出来的大小。
struct ReaderTipItemSizeKey: PreferenceKey {
    static let defaultValue: [String: CGSize] = [:]
    static func reduce(value: inout [String: CGSize], nextValue: () -> [String: CGSize]) {
        value.merge(nextValue()) { $1 }
    }
}

/// 编辑时浮在正文中间的工具条：「首页 / 正文」、添加组件、退出编辑。
struct ReaderTipEditToolbar: View {
    @Binding var editsFirstPage: Bool
    let tint: Color
    let background: Color
    let dark: Bool
    let onAdd: () -> Void
    let onMore: () -> Void
    let onExit: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 2) {
                segment("首页", selected: editsFirstPage) { editsFirstPage = true }
                segment("正文", selected: !editsFirstPage) { editsFirstPage = false }
            }
            .padding(3)
            .background { ReaderPanelSurface(shape: Capsule(), tint: background, dark: dark) }
            pill("plus", "添加组件", action: onAdd)
            HStack(spacing: 8) {
                pill("slider.horizontal.3", "更多", action: onMore)
                pill("chevron.down", "退出编辑", action: onExit)
            }
        }
        .foregroundStyle(tint)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.tipEditor.toolbar")
    }

    private func segment(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(selected ? Color.white : tint.opacity(0.75))
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background { if selected { Capsule().fill(Color.accentColor) } }
        }
        .buttonStyle(.plain)
    }

    private func pill(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background { ReaderPanelSurface(shape: Capsule(), tint: background, dark: dark) }
        }
        .buttonStyle(.plain)
    }
}

/// 「添加正文组件 / 添加首页组件」面板。
struct ReaderTipAddSheet: View {
    let firstPage: Bool
    let onAdd: (ReaderTipKind) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: ReaderTipKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Spacer()
                Text(firstPage ? "添加首页组件" : "添加正文组件")
                    .font(.headline)
                Spacer()
            }
            .overlay(alignment: .trailing) {
                Button("取消") { dismiss() }
                    .font(.subheadline)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("添加后可继续摆放").font(.subheadline.weight(.semibold))
                Text("新组件会先放在页面中间，按住可以拖到页面任意位置；拖进页眉或页脚那一行会自动对齐。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(ReaderTipKind.groups, id: \.0) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(group.0).font(.caption2).foregroundStyle(.secondary)
                            ReaderTipChipFlow(kinds: group.1, selection: $selection)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button {
                if let selection { onAdd(selection) }
                dismiss()
            } label: {
                Text("添加组件")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(Capsule().fill(Color.orange.opacity(selection == nil ? 0.45 : 1)))
            }
            .buttonStyle(.plain)
            .disabled(selection == nil)
            .accessibilityIdentifier("reader.tipEditor.add")
        }
        .padding(20)
    }
}

/// 一组组件按钮，按宽度自动换行（iOS 15 可用的简单流式排列）。
private struct ReaderTipChipFlow: View {
    let kinds: [ReaderTipKind]
    @Binding var selection: ReaderTipKind?

    var body: some View {
        let rows = stride(from: 0, to: kinds.count, by: 4).map { Array(kinds[$0..<min($0 + 4, kinds.count)]) }
        VStack(alignment: .leading, spacing: 8) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: 8) {
                    ForEach(rows[index]) { kind in
                        Button { selection = kind } label: {
                            Text(kind.title)
                                .font(.caption)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .foregroundStyle(selection == kind ? Color.white : Color.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(selection == kind ? Color.orange : Color.primary.opacity(0.06)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

/// 阅读页里页眉页脚编辑的状态（合成一个值存，阅读页少几个属性）。
struct ReaderTipEditorState {
    var editing = false
    var firstPage = false
    var selectedID: String?
    var showsAdd = false
    var editingComponent: ReaderTipComponent?
    /// 页眉 / 页脚两行在阅读区域里的位置。
    var bandFrames: [Int: CGRect] = [:]
    /// 打开阅读页的时间（「阅读时长」组件用）。
    var openedAt = Date()
}

/// 编辑自定义文本 / 日期格式。
struct ReaderTipTextEditor: View {
    let component: ReaderTipComponent
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Text(component.kind.title).font(.headline)
                Spacer()
                Button("完成") {
                    onSave(text)
                    dismiss()
                }
                .font(.body.weight(.semibold))
            }
            TextField(component.kind == .customDate ? "日期格式，例如 yyyy-MM-dd HH:mm" : "要显示的文字", text: $text)
                .textFieldStyle(.roundedBorder)
            if component.kind == .customDate {
                Text("yyyy 年，MM 月，dd 日，HH 时，mm 分，ss 秒，EEEE 星期。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .onAppear { text = component.text }
    }
}

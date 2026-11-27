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
            // 一个位置原来显示两项时，两项并排（向中间错开一点）。
            for (offset, kind) in kinds.enumerated() {
                let shift = Double(offset) * (x > 0.5 ? -0.16 : 0.16)
                let position = kinds.count > 1 && x > 0.5 ? x + shift - 0.0 : x + shift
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

    /// 「第二章 木鸢」→「木鸢」；拆不出来时原样返回。
    static func shortChapter(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = "^\\s*(第[\\d零一二三四五六七八九十百千万〇两]+[章节回卷集部篇]|Chapter\\s*\\d+|\\d+[.、])\\s*"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return trimmed }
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

/// 页眉或页脚这一行（只显示）：按组件的横向位置摆放；自由摆放的组件不在这里画。
struct ReaderTipBandView: View {
    let components: [ReaderTipComponent]
    let values: ReaderTipValues
    let color: Color
    var editing = false
    let band: Int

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
                                           value: [band: proxy.frame(in: .named(ReaderTipCanvasView.space))])
                }
            }
    }

    private var bandContent: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            ZStack(alignment: .leading) {
                Color.clear.frame(width: width, height: max(proxy.size.height, 1))
                if editing {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(color.opacity(0.22), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
                        .padding(.vertical, -3)
                } else {
                    ForEach(components.filter { $0.band == band && $0.y == nil }) { component in
                        ReaderTipComponentView(component: component, values: values, color: color)
                            .fixedSize()
                            .alignmentGuide(.leading) { dimensions in
                                let center = CGFloat(component.x) * width
                                return -min(max(center - dimensions.width / 2, 0), max(width - dimensions.width, 0))
                            }
                    }
                }
            }
            .frame(width: width, height: proxy.size.height, alignment: .leading)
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
/// - 编辑时画全部组件：按住直接拖到任意位置（拖进页眉 / 页脚那一行会吸附回行内），
///   轻点选中后上方出现「编辑 / 删除」两个圆按钮（独立于组件本身的手势，点起来不会被拖动抢走）。
struct ReaderTipCanvasView: View {
    static let space = "readerTipCanvas"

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

    @State private var dragID: String?
    @State private var dragOffset: CGSize = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: max(size.width, 1), height: max(size.height, 1))
            ForEach(visibleComponents) { component in
                item(component)
            }
            if editing, let id = selectedID, dragID == nil,
               let component = components.first(where: { $0.id == id }),
               let center = resolvedCenter(of: component) {
                actionButtons(component)
                    .alignmentGuide(.leading) { d in -clampX(center.x - d.width / 2, width: d.width) }
                    .alignmentGuide(.top) { d in
                        let above = center.y - 22 - d.height
                        return -(above >= 4 ? above : center.y + 22)
                    }
                    .zIndex(3)
            }
        }
        .frame(width: max(size.width, 1), height: max(size.height, 1), alignment: .topLeading)
    }

    private var visibleComponents: [ReaderTipComponent] {
        editing ? components : components.filter { $0.y != nil }
    }

    /// 组件中心在画布里的位置。
    func resolvedCenter(of component: ReaderTipComponent) -> CGPoint? {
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
            let dragging = dragID == component.id
            let selected = selectedID == component.id
            ReaderTipComponentView(component: component, values: values, color: color)
                .fixedSize()
                .padding(.horizontal, editing ? 7 : 0)
                .padding(.vertical, editing ? 4 : 0)
                .background {
                    if editing {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(color.opacity(dragging ? 0.16 : 0.08))
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(selected ? Color.accentColor : color.opacity(0.3),
                                          lineWidth: selected ? 1.4 : 0.6)
                    }
                }
                .scaleEffect(dragging ? 1.08 : 1)
                .contentShape(Rectangle().inset(by: -8))
                .alignmentGuide(.leading) { d in -clampX(center.x - d.width / 2, width: d.width) }
                .alignmentGuide(.top) { d in -clampY(center.y - d.height / 2, height: d.height) }
                .offset(dragging ? dragOffset : .zero)
                .zIndex(dragging ? 2 : (selected ? 1 : 0))
                .onTapGesture {
                    guard editing else { return }
                    onSelect(selected ? nil : component.id)
                }
                .highPriorityGesture(editing ? dragGesture(component, start: center) : nil)
                .allowsHitTesting(editing)
                .accessibilityLabel(component.kind.title)
        }
    }

    private func dragGesture(_ component: ReaderTipComponent, start: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
            .onChanged { value in
                if dragID != component.id {
                    dragID = component.id
                    if selectedID != component.id { onSelect(component.id) }
                }
                dragOffset = value.translation
            }
            .onEnded { value in
                let end = CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height)
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    dragID = nil
                    dragOffset = .zero
                    commitMove(component, to: end)
                }
            }
    }

    private func commitMove(_ component: ReaderTipComponent, to point: CGPoint) {
        // 拖进页眉 / 页脚那一行（上下各留一点余量）：放回行内。
        for (band, frame) in bandFrames where frame.width > 0 {
            if frame.insetBy(dx: -4, dy: -10).contains(point) {
                let x = Double(min(max((point.x - frame.minX) / frame.width, 0), 1))
                onMove(component.id, x, nil, band)
                return
            }
        }
        let width = max(size.width, 1), height = max(size.height, 1)
        let x = Double(min(max(point.x / width, 0), 1))
        let y = Double(min(max(point.y / height, 0), 1))
        onMove(component.id, x, y, component.band)
    }

    private func actionButtons(_ component: ReaderTipComponent) -> some View {
        HStack(spacing: 10) {
            if component.kind.isEditable {
                circleButton("pencil", tint: .accentColor, label: "编辑组件") { onEdit(component) }
            }
            circleButton("trash", tint: .red, label: "删除组件") { onDelete(component.id) }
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

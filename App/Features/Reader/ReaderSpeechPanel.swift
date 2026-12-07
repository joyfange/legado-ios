import AVFoundation
import SwiftUI
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

// 阅读页朗读（参考应用 1:1）：点底栏「朗读」后，底栏换成朗读面板——
// 章节名 + 第几段、上一段 / 暂停 / 下一段、语速、定时关闭、切换语音 / 播放器 / 角色配音 / 朗读设置；
// 「播放器」是全屏的听书界面（封面、进度、定时、目录）。
// 这些视图都放在独立的结构体里，阅读页本身只多几个状态，不再加长它的修饰链（避免主线程栈过深）。

// MARK: - 面板底

/// 阅读页大块面板的底：iOS 26 起用系统玻璃（裁掉外圈投影），更早的系统用薄磨砂 + 淡阅读底色。
struct ReaderPanelSurface<S: InsettableShape>: View {
    let shape: S
    let tint: Color
    let dark: Bool
    var reduceTransparency = false

    @AppStorage(AppGlassMode.storageKey) private var glassEnabled = true

    var body: some View {
        ZStack {
            if reduceTransparency || !glassEnabled {
                shape.fill(tint)
            } else if #available(iOS 26.0, *) {
                // 默认就是系统玻璃（Liquid Glass，和参考应用一样能透出后面模糊的正文），只叠很淡的阅读底色；
                // 按形状裁掉玻璃外圈的投影（浅色纸色上那一圈灰影）。
                Color.clear
                    .glassEffect(.regular.tint(tint.opacity(dark ? 0.22 : 0.16)), in: shape)
                    .clipShape(shape)
            } else {
                // 更早的系统：薄磨砂 + 淡底色，能透出后面的正文。
                shape.fill(.ultraThinMaterial)
                shape.fill(tint.opacity(0.30))
                shape.fill(Color.white.opacity(dark ? 0.03 : 0.14))
            }
            shape.strokeBorder(Color.white.opacity(dark ? 0.10 : 0.55), lineWidth: 0.6)
        }
        .environment(\.colorScheme, dark ? .dark : .light)
        .contentShape(shape)
        .accessibilityHidden(true)
    }
}

// MARK: - 数据

/// 阅读页里朗读界面的状态（合成一个值存，阅读页少几个属性）。
struct ReaderSpeechUIState: Equatable {
    var showsPanel = false
    var showsPlayer = false
    var showsRoles = false
    /// 定时「本章结束」：读完这一章就停。
    var stopsAtChapterEnd = false
    /// 起点在段落中间时，第一段实际开始的位置（跟读高亮和翻页用）。
    var firstSegmentStart: Int?
    var firstSegmentParagraph: Int?
}

/// 播放器目录里的一章（目录序号 + 标题）。
struct ReaderSpeechChapterItem: Identifiable, Equatable {
    let id: Int
    let title: String
}

/// 「切换语音」里的一项：系统语音或在线朗读源。
struct ReaderVoiceOption: Identifiable, Equatable {
    /// "sys:<语音标识>"（空标识 = 系统默认）或 "http:<朗读源 id>"
    let id: String
    let title: String
    let group: String
}

enum ReaderSpeechTimer {
    /// 定时关闭的档位（分钟），面板上的 − / + 在这些档位之间切换。
    static let steps = [0, 10, 15, 20, 30, 45, 60, 90, 120]

    static func next(after minutes: Int, direction: Int) -> Int {
        if direction > 0 { return steps.first { $0 > minutes } ?? steps.last! }
        return steps.last { $0 < minutes } ?? 0
    }
}

/// 语速：存储的 ttsSpeechRate（0…45，5 为正常）与倍速互换。
enum ReaderSpeechRate {
    static func multiplier(rate: Int, followsSystem: Bool) -> Double {
        followsSystem ? 1 : Double(min(max(rate, 0), 45) + 5) / 10
    }

    static func rate(for multiplier: Double) -> Int {
        min(max(Int((multiplier * 10).rounded()) - 5, 0), 45)
    }

    static func label(_ multiplier: Double) -> String {
        let rounded = (multiplier * 10).rounded() / 10
        if rounded == rounded.rounded() { return "\(Int(rounded))x" }
        return String(format: "%.1fx", rounded)
    }
}

// MARK: - 朗读面板

struct ReaderSpeechPanel: View {
    @ObservedObject var speech: ReaderSpeechController
    let chapterTitle: String
    let paragraphCount: Int
    let tint: Color
    let multiplier: Double
    let timerMinutes: Int
    let timerRemaining: Int
    let stopsAtChapterEnd: Bool
    let voices: [ReaderVoiceOption]
    let selectedVoiceID: String
    let onClose: () -> Void
    let onRateChange: (Double) -> Void
    let onTimerStep: (Int) -> Void
    let onToggleChapterEnd: () -> Void
    let onSelectVoice: (String) -> Void
    let onOpenPlayer: () -> Void
    let onOpenRoles: () -> Void
    let onOpenSettings: () -> Void
    let onStart: () -> Void

    @State private var draftMultiplier: Double? = nil

    private static let accent = Color(red: 0.0, green: 0.48, blue: 1.0)

    private var paragraphText: String {
        let total = max(paragraphCount, 1)
        let current = min(max(speech.currentSegmentIndex + 1, 1), total)
        return "\(current) / \(total) 段"
    }

    private var timerText: String {
        if stopsAtChapterEnd { return "本章结束后关闭" }
        if timerRemaining > 0 { return "\(timerRemaining) 分钟后关闭" }
        return "定时关闭"
    }

    var body: some View {
        VStack(spacing: 14) {
            header
            controls
            speedRow
            timerRow
            actionTiles
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .accessibilityIdentifier("reader.speechPanel")
    }

    private var header: some View {
        HStack(spacing: 10) {
            ReaderSpeechWave(active: speech.isSpeaking, color: Color.orange)
                .frame(width: 18, height: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(chapterTitle.isEmpty ? "朗读" : chapterTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(paragraphText)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(tint.opacity(0.55))
            }
            Spacer(minLength: 8)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(tint.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起朗读面板")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(tint.opacity(0.04)))
    }

    private var controls: some View {
        HStack {
            Spacer()
            Button { speech.previousSegment() } label: {
                Image(systemName: "backward.fill").font(.system(size: 26))
                    .frame(width: 56, height: 50)
            }
            .buttonStyle(.plain)
            .disabled(!speech.isActive)
            .accessibilityLabel("上一段")
            Spacer()
            Button {
                if speech.isActive { speech.togglePause() } else { onStart() }
            } label: {
                Image(systemName: speech.isSpeaking || (speech.isWaitingForChapter && !speech.isPaused) ? "pause.fill" : "play.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(Self.accent))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(speech.isSpeaking || (speech.isWaitingForChapter && !speech.isPaused) ? "暂停" : "继续朗读")
            .accessibilityIdentifier("reader.speechPanel.playPause")
            Spacer()
            Button { speech.nextSegment() } label: {
                Image(systemName: "forward.fill").font(.system(size: 26))
                    .frame(width: 56, height: 50)
            }
            .buttonStyle(.plain)
            .disabled(!speech.isActive)
            .accessibilityLabel("下一段")
            Spacer()
        }
    }

    private var speedRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "speedometer")
                .font(.system(size: 13))
                .foregroundStyle(tint.opacity(0.55))
                .frame(width: 22)
            Slider(value: Binding(
                get: { draftMultiplier ?? multiplier },
                set: { draftMultiplier = (($0 * 10).rounded()) / 10 }
            ), in: 0.5...3.0, onEditingChanged: { editing in
                if !editing, let value = draftMultiplier {
                    onRateChange(value)
                    draftMultiplier = nil
                }
            })
            .tint(Self.accent)
            .accessibilityLabel("语速")
            Text(ReaderSpeechRate.label(draftMultiplier ?? multiplier))
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
                .frame(minWidth: 34, alignment: .trailing)
        }
        .padding(.horizontal, 4)
    }

    private var timerRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "moon")
                .font(.system(size: 13))
                .foregroundStyle(tint.opacity(0.55))
                .frame(width: 22)
            circleButton("minus", label: "定时减少") { onTimerStep(-1) }
                .disabled(timerMinutes == 0 && !stopsAtChapterEnd)
            Text(timerText)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
            circleButton("plus", label: "定时增加") { onTimerStep(1) }
            Button(action: onToggleChapterEnd) {
                Text("本章")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(Capsule().fill(stopsAtChapterEnd ? Self.accent.opacity(0.16) : tint.opacity(0.07)))
                    .foregroundStyle(stopsAtChapterEnd ? Self.accent : tint)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("本章结束后停止")
            .accessibilityAddTraits(stopsAtChapterEnd ? .isSelected : [])
        }
        .padding(.horizontal, 4)
    }

    private func circleButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(Circle().fill(tint.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var actionTiles: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(groupedVoices, id: \.0) { group, items in
                    Section(group) {
                        ForEach(items) { item in
                            Button { onSelectVoice(item.id) } label: {
                                if item.id == selectedVoiceID {
                                    Label(item.title, systemImage: "checkmark")
                                } else {
                                    Text(item.title)
                                }
                            }
                        }
                    }
                }
            } label: {
                tileLabel("person.wave.2", "切换语音")
            }
            .accessibilityLabel("切换语音")
            tile("play.rectangle", "播放器", action: onOpenPlayer)
            tile("person.2.wave.2", "角色配音", action: onOpenRoles)
            tile("gearshape", "朗读设置", action: onOpenSettings)
        }
    }

    private var groupedVoices: [(String, [ReaderVoiceOption])] {
        var order: [String] = []
        var map: [String: [ReaderVoiceOption]] = [:]
        for item in voices {
            if map[item.group] == nil { order.append(item.group) }
            map[item.group, default: []].append(item)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    private func tile(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { tileLabel(symbol, title) }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
    }

    private func tileLabel(_ symbol: String, _ title: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 17))
            Text(title).font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity, minHeight: 56)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(tint.opacity(0.06)))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// 面板左上角跳动的声波（朗读中才动）。
struct ReaderSpeechWave: View {
    let active: Bool
    let color: Color

    var body: some View {
        if active {
            TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
                bars(time: context.date.timeIntervalSinceReferenceDate)
            }
        } else {
            bars(time: nil)
        }
    }

    private func bars(time: Double?) -> some View {
        GeometryReader { proxy in
            HStack(alignment: .center, spacing: proxy.size.width * 0.12) {
                ForEach(0..<4, id: \.self) { index in
                    let base: [Double] = [0.45, 0.85, 0.6, 0.35]
                    let level: Double = {
                        guard let time else { return base[index] }
                        return 0.3 + 0.7 * abs(sin(time * (3.2 + Double(index) * 0.9) + Double(index)))
                    }()
                    Capsule()
                        .fill(color)
                        .frame(width: proxy.size.width * 0.16, height: max(3, proxy.size.height * level))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 全屏播放器

struct ReaderSpeechPlayerView: View {
    @ObservedObject var speech: ReaderSpeechController
    let bookName: String
    let author: String
    let coverURL: String?
    let chapterTitle: String
    let chapterNumber: Int
    let chapterCount: Int
    let paragraphCount: Int
    let chapters: [ReaderSpeechChapterItem]
    let currentChapterIndex: Int
    let multiplier: Double
    let timerMinutes: Int
    let stopsAtChapterEnd: Bool
    let onRateChange: (Double) -> Void
    let onSelectTimer: (Int) -> Void
    let onSeekParagraph: (Int) -> Void
    let onSelectChapter: (Int) -> Void
    let onOpenSettings: () -> Void
    let onStart: () -> Void
    let onStop: () -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("speechPlayerStyle") private var style = "classic"
    @State private var scrubFraction: Double? = nil
    @State private var showsChapters = false

    private var immersive: Bool { style == "immersive" }
    private var ink: Color { immersive ? .white : Color(white: 0.1) }
    private var secondary: Color { immersive ? Color.white.opacity(0.7) : Color(white: 0.45) }

    private var paragraphFraction: Double {
        let total = max(paragraphCount, 1)
        guard total > 1 else { return 0 }
        return Double(min(max(speech.currentSegmentIndex, 0), total - 1)) / Double(total - 1)
    }

    private var shownParagraph: Int {
        let total = max(paragraphCount, 1)
        if let scrubFraction { return Int((scrubFraction * Double(total - 1)).rounded()) + 1 }
        return min(max(speech.currentSegmentIndex + 1, 1), total)
    }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 12)
                BookCoverArtwork(title: bookName, author: author, remoteURL: coverURL,
                                 width: min(proxy.size.width - 96, 320), height: min(proxy.size.width - 96, 320))
                    .frame(width: min(proxy.size.width - 96, 320), height: min(proxy.size.width - 96, 320))
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .shadow(color: .black.opacity(immersive ? 0.4 : 0.18), radius: 18, y: 10)
                Spacer(minLength: 20)
                VStack(spacing: 6) {
                    Text(chapterTitle)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    Text("\(author.isEmpty ? bookName : author) · 第 \(chapterNumber)/\(chapterCount) 章")
                        .font(.system(size: 13))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                    Menu {
                        ForEach([0.8, 1.0, 1.2, 1.5, 2.0, 2.5, 3.0], id: \.self) { value in
                            Button { onRateChange(value) } label: {
                                if abs(value - multiplier) < 0.05 {
                                    Label(ReaderSpeechRate.label(value), systemImage: "checkmark")
                                } else {
                                    Text(ReaderSpeechRate.label(value))
                                }
                            }
                        }
                    } label: {
                        Text(ReaderSpeechRate.label(multiplier))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(secondary)
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(Capsule().fill(ink.opacity(0.08)))
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 28)
                progress
                    .padding(.horizontal, 28)
                    .padding(.top, 22)
                transport
                    .padding(.top, 26)
                Spacer(minLength: 20)
                bottomBar
                    .padding(.horizontal, 44)
                    .padding(.bottom, max(proxy.safeAreaInsets.bottom, 16) + 8)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background { background.ignoresSafeArea() }
        }
        .sheet(isPresented: $showsChapters) {
            ReaderSpeechChapterList(chapters: chapters, currentIndex: currentChapterIndex) { index in
                showsChapters = false
                onSelectChapter(index)
            }
            .readingPresentationDetents([.medium, .large])
        }
        .accessibilityIdentifier("reader.speechPlayer")
    }

    @ViewBuilder private var background: some View {
        if immersive {
            ZStack {
                BookCoverArtwork(title: bookName, author: author, remoteURL: coverURL, width: 300, height: 300)
                    .scaledToFill()
                    .blur(radius: 50)
                    .scaleEffect(1.6)
                Color.black.opacity(0.35)
            }
            .clipped()
        } else {
            LinearGradient(colors: [Color(white: 0.95), Color(white: 0.89)], startPoint: .top, endPoint: .bottom)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                onStop()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(ink.opacity(0.08)))
            }
            .accessibilityLabel("停止朗读并关闭")
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 30, height: 30)
            }
            .accessibilityLabel("收起播放器")
            Spacer()
            Button {
                style = immersive ? "classic" : "immersive"
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: immersive ? "moon.stars" : "sun.max")
                    Text(immersive ? "沉浸" : "经典")
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Capsule().fill(ink.opacity(0.08)))
            }
            .accessibilityLabel("切换播放器样式")
        }
        .buttonStyle(.plain)
        .foregroundStyle(secondary)
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 6) {
            Slider(value: Binding(
                get: { scrubFraction ?? paragraphFraction },
                set: { scrubFraction = min(max($0, 0), 1) }
            ), in: 0...1, onEditingChanged: { editing in
                guard !editing, let fraction = scrubFraction else { return }
                let total = max(paragraphCount, 1)
                onSeekParagraph(Int((fraction * Double(total - 1)).rounded()))
                scrubFraction = nil
            })
            .tint(Color(red: 0.93, green: 0.23, blue: 0.23))
            .accessibilityLabel("朗读进度")
            Text("\(shownParagraph) / \(max(paragraphCount, 1)) 段")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(secondary)
        }
    }

    private var transport: some View {
        HStack {
            Spacer()
            Button { speech.previousSegment() } label: {
                Image(systemName: "backward.fill").font(.system(size: 34)).frame(width: 64, height: 64)
            }
            .disabled(!speech.isActive)
            .accessibilityLabel("上一段")
            Spacer()
            Button {
                if speech.isActive { speech.togglePause() } else { onStart() }
            } label: {
                Image(systemName: speech.isSpeaking || (speech.isWaitingForChapter && !speech.isPaused) ? "pause.fill" : "play.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(immersive ? Color.black : Color.white)
                    .frame(width: 76, height: 76)
                    .background(Circle().fill(immersive ? Color.white : Color(white: 0.08)))
            }
            .accessibilityLabel(speech.isSpeaking || (speech.isWaitingForChapter && !speech.isPaused) ? "暂停" : "播放")
            Spacer()
            Button { speech.nextSegment() } label: {
                Image(systemName: "forward.fill").font(.system(size: 34)).frame(width: 64, height: 64)
            }
            .disabled(!speech.isActive)
            .accessibilityLabel("下一段")
            Spacer()
        }
        .buttonStyle(.plain)
        .foregroundStyle(ink)
    }

    private var bottomBar: some View {
        HStack {
            Button(action: onOpenSettings) {
                Image(systemName: "gearshape").font(.system(size: 21)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("朗读设置")
            Spacer()
            Menu {
                Button { onSelectTimer(-1) } label: {
                    timerLabel("本章结束", selected: stopsAtChapterEnd)
                }
                ForEach([120, 90, 60, 45, 30, 20, 15, 10], id: \.self) { minutes in
                    Button { onSelectTimer(minutes) } label: {
                        timerLabel("\(minutes) 分钟", selected: !stopsAtChapterEnd && timerMinutes == minutes)
                    }
                }
                Button { onSelectTimer(0) } label: {
                    timerLabel("关闭", selected: !stopsAtChapterEnd && timerMinutes == 0)
                }
            } label: {
                Image(systemName: (timerMinutes > 0 || stopsAtChapterEnd) ? "moon.fill" : "moon")
                    .font(.system(size: 21)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("定时关闭")
            Spacer()
            Button { showsChapters = true } label: {
                Image(systemName: "list.bullet").font(.system(size: 21)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("目录")
        }
        .buttonStyle(.plain)
        .foregroundStyle(secondary)
    }

    @ViewBuilder private func timerLabel(_ title: String, selected: Bool) -> some View {
        if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
    }
}

/// 播放器里的目录：可搜索，点一章从这一章开始朗读。
private struct ReaderSpeechChapterList: View {
    let chapters: [ReaderSpeechChapterItem]
    let currentIndex: Int
    let onSelect: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [ReaderSpeechChapterItem] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return chapters }
        return chapters.filter { $0.title.localizedCaseInsensitiveContains(text) }
    }

    var body: some View {
        ReadingNavigationStack {
            ScrollViewReader { reader in
                List(filtered) { item in
                    Button { onSelect(item.id) } label: {
                        HStack {
                            Text(item.title)
                                .lineLimit(1)
                                .foregroundStyle(item.id == currentIndex ? Color.red : Color.primary)
                            Spacer()
                            if item.id == currentIndex {
                                ReaderSpeechWave(active: false, color: .red).frame(width: 14, height: 12)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id(item.id)
                }
                .listStyle(.plain)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索章节")
                .onAppear { reader.scrollTo(currentIndex, anchor: .center) }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

// MARK: - 角色配音

/// 参考应用的「角色配音」：旁白、未知角色各选一个声音（可试听），重新分析本章、清除本书分析缓存。
struct ReaderRoleDubbingSheet: View {
    let bookName: String
    let onReanalyze: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = AIRoleSpeechStore.shared
    @State private var voice: AIRoleBookVoice
    @State private var cleared = false
    @State private var reanalyzed = false
    @State private var auditioner = AVSpeechSynthesizer()

    init(bookName: String, onReanalyze: @escaping () -> Void) {
        self.bookName = bookName
        self.onReanalyze = onReanalyze
        _voice = State(initialValue: AIRoleBookVoice.load(bookName: bookName))
    }

    private var voices: [AVSpeechSynthesisVoice] { SpeechVoiceCatalog.chineseVoices }

    private func shortLabel(_ item: AVSpeechSynthesisVoice) -> String {
        let region: String = switch item.language {
        case "zh-CN": "普通话"
        case "zh-HK": "粤语"
        case "zh-TW": "台湾"
        default: item.language
        }
        return "\(item.name) (\(region))"
    }

    private var narratorLabel: String {
        guard let current = AVSpeechSynthesisVoice(identifier: voice.narratorVoiceID) else { return "跟随朗读设置" }
        return shortLabel(current)
    }

    private var unknownLabel: String {
        switch voice.unknownMode {
        case "male": "男声角色"
        case "female": "女声角色"
        default: "跟随旁白"
        }
    }

    var body: some View {
        ReadingNavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("角色与语音")
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.horizontal, 6)
                    Menu {
                        Button { voice.narratorVoiceID = "" } label: {
                            check("跟随朗读设置", voice.narratorVoiceID.isEmpty)
                        }
                        ForEach(voices, id: \.identifier) { item in
                            Button { voice.narratorVoiceID = item.identifier } label: {
                                check(shortLabel(item), voice.narratorVoiceID == item.identifier)
                            }
                        }
                    } label: {
                        row(icon: "book.closed.fill", iconColor: .orange, title: "旁白", value: narratorLabel) {
                            audition(voiceID: voice.narratorVoiceID)
                        }
                    }
                    Menu {
                        ForEach([("narrator", "跟随旁白"), ("male", "男声角色"), ("female", "女声角色")], id: \.0) { mode, title in
                            Button { voice.unknownMode = mode } label: { check(title, voice.unknownMode == mode) }
                        }
                    } label: {
                        row(icon: "questionmark.circle", iconColor: .orange, title: "未知角色", value: unknownLabel) {
                            audition(voiceID: voice.unknownMode == "narrator" ? voice.narratorVoiceID : "")
                        }
                    }
                    Text("未单独绑定的角色会跟随旁白；未知角色用于无法可靠识别说话人的对话。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                    if !store.settings.isActive {
                        Text("AI 多角色朗读未开启：在「朗读设置 › AI 多角色朗读」里开启后，对白会按角色换声音。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                    }
                    actionRow(icon: "arrow.clockwise", title: reanalyzed ? "已重新分析本章" : "重新分析本章") {
                        store.clearCache()
                        voice.save(bookName: bookName)
                        reanalyzed = true
                        onReanalyze()
                    }
                    .padding(.top, 6)
                    actionRow(icon: "trash", title: cleared ? "已清除本书分析缓存" : "清除本书分析缓存") {
                        store.clearCache()
                        cleared = true
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle("角色配音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        auditioner.stopSpeaking(at: .immediate)
                        voice.save(bookName: bookName)
                        dismiss()
                    }
                }
            }
        }
        .readingPresentationDetents([.medium, .large])
        .readingPresentationDragIndicator()
    }

    private func audition(voiceID: String) {
        auditioner.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: "这是旁白的声音，用来朗读叙述部分。")
        utterance.voice = AVSpeechSynthesisVoice(identifier: voiceID) ?? AVSpeechSynthesisVoice(language: "zh-CN")
        auditioner.speak(utterance)
    }

    @ViewBuilder private func check(_ title: String, _ selected: Bool) -> some View {
        if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    private func row(icon: String, iconColor: Color, title: String, value: String,
                     onAudition: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(iconColor).frame(width: 22)
            Text(title).foregroundStyle(Color.primary)
            Spacer(minLength: 8)
            Image(systemName: "play.circle")
                .font(.system(size: 17))
                .foregroundStyle(Color.primary.opacity(0.75))
                .onTapGesture(perform: onAudition)
                .accessibilityLabel("试听")
            Text(value)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.05)))
    }

    private func actionRow(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 17)).frame(width: 24)
                Text(title)
                Spacer()
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 14)
            .frame(minHeight: 50)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.05)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

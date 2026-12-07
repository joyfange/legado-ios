import AVFoundation
import SwiftUI
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

// 阅读页朗读（仿 Yuedu-reader，自行实现）：点底栏「朗读」后菜单收起、开始朗读，左下方浮出朗读胶囊；
// 轻点胶囊的封面（或再点「朗读」）从底部浮起朗读面板——段落进度、上一章 / 暂停 / 下一章、语速、
// 定时停止、语音源、角色配音、高亮与屏幕；「播放器」是全屏的听书界面（封面、进度、定时、目录）。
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

/// 语速：存储的 ttsSpeechRate（0…45，5 为正常）与倍速互换。
enum ReaderSpeechRate {
    static func multiplier(rate: Int, followsSystem: Bool) -> Double {
        followsSystem ? 1 : Double(min(max(rate, 0), 45) + 5) / 10
    }

    static func rate(for multiplier: Double) -> Int {
        min(max(Int((multiplier * 10).rounded()) - 5, 0), 45)
    }

    /// 「语速跟随系统」已去掉：iOS 没有可跟随的系统朗读语速，开着时就是 1 倍，和语速档位里的 1× 重复。
    /// 旧版本开着它的，换成 1 倍语速（效果不变），之后语速只看档位 / 微调。
    static func migrateFollowSystem(_ defaults: UserDefaults = .standard) {
        guard defaults.bool(forKey: "ttsFollowSys") else { return }
        defaults.set(false, forKey: "ttsFollowSys")
        defaults.set(5, forKey: "ttsSpeechRate")
    }

    static func label(_ multiplier: Double) -> String {
        let rounded = (multiplier * 10).rounded() / 10
        if rounded == rounded.rounded() { return "\(Int(rounded))x" }
        return String(format: "%.1fx", rounded)
    }
}

/// 「朗读设置 → 试听系统语音」（Yuedu-reader 的「測試播放」）：用选中的系统语音、语速、音调读一句示例；再点一次停止。
@MainActor enum ReaderSpeechAudition {
    private static let synthesizer = AVSpeechSynthesizer()
    static let sample = "你好，这是朗读试听。选一本喜欢的书，开始聆听吧。"

    static func toggle(voiceIdentifier: String, multiplier: Double, pitch: Double) {
        if synthesizer.isSpeaking {
            stop()
            return
        }
        let utterance = AVSpeechUtterance(string: sample)
        utterance.voice = (voiceIdentifier.isEmpty ? nil : AVSpeechSynthesisVoice(identifier: voiceIdentifier))
            ?? AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = min(max(AVSpeechUtteranceDefaultSpeechRate * Float(multiplier), AVSpeechUtteranceMinimumSpeechRate),
                             AVSpeechUtteranceMaximumSpeechRate)
        utterance.pitchMultiplier = Float(min(max(pitch, 0.5), 2))
        synthesizer.speak(utterance)
    }

    static func stop() {
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }
}

// MARK: - 朗读面板

/// 朗读面板、悬浮胶囊共用的底：跟随外观主题时用主题卡片，否则用阅读页面板的玻璃（iOS 26 系统玻璃 / 更早的磨砂）。
struct ReaderSpeechSurface<S: InsettableShape>: View {
    let shape: S
    let tint: Color
    let dark: Bool
    var reduceTransparency = false
    var followsTheme = false

    var body: some View {
        if followsTheme {
            ThemeSurface(shape: shape, isCard: true)
                .environment(\.colorScheme, dark ? .dark : .light)
        } else {
            ReaderPanelSurface(shape: shape, tint: tint, dark: dark, reduceTransparency: reduceTransparency)
        }
    }
}

/// 面板和胶囊的外观参数（阅读页传进来，两处一致）。
struct ReaderSpeechChrome {
    var tint: Color
    var dark: Bool
    var reduceTransparency = false
    var followsTheme = false

    func surface<S: InsettableShape>(_ shape: S) -> ReaderSpeechSurface<S> {
        ReaderSpeechSurface(shape: shape, tint: tint, dark: dark, reduceTransparency: reduceTransparency, followsTheme: followsTheme)
    }

    /// 面板里一组设置的卡片底（玻璃上再垫一层半透明白，和参考应用的分组卡片一样）。
    var cardFill: Color { dark ? Color.white.opacity(0.08) : Color.white.opacity(0.66) }
    var ink: Color { dark ? Color(white: 0.92) : Color(white: 0.1) }
    var secondary: Color { dark ? Color(white: 0.62) : Color(white: 0.45) }
}

/// 定时停止的选项：-1 本章结束，0 关闭，其余为分钟。面板菜单和「朗读设置 → 默认定时」共用。
enum ReaderSpeechTimerOption {
    static let minutes = [10, 15, 20, 30, 45, 60, 90, 120]

    static func title(_ value: Int) -> String {
        switch value {
        case ..<0: return "本章结束"
        case 0: return "关闭"
        default: return "\(value) 分钟"
        }
    }
}

/// 语速：一键档位（存储精度是 0.1 倍，所以是 0.8 / 1.2 而不是 0.75 / 1.25）和 ± 微调的范围。
enum ReaderSpeechRatePreset {
    static let presets: [Double] = [0.8, 1.0, 1.2, 1.5, 2.0]
    static let range: ClosedRange<Double> = 0.5...5.0
    static let step = 0.1
    /// 系统语音（AVSpeechSynthesizer）最快只有默认语速的 2 倍，再快没有效果。
    static let systemVoiceLimit = 2.0

    static func stepped(_ multiplier: Double, by direction: Int) -> Double {
        let next = ((multiplier + Double(direction) * step) * 10).rounded() / 10
        return min(max(next, range.lowerBound), range.upperBound)
    }

    static func matches(_ preset: Double, _ multiplier: Double) -> Bool { abs(preset - multiplier) < 0.05 }
}

/// 阅读页的朗读面板（仿 Yuedu-reader 的「語音朗讀」面板，自行实现）：从底部浮起的圆角玻璃卡片——
/// 封面、章节名和「书名 · 段落 x / y」、完成；段落进度条（拖动跳段）；上一章 / 播放暂停 / 下一章；
/// 语速（档位 + 微调）；定时停止、语音源、角色配音、高亮与屏幕、更多朗读设置。
struct ReaderSpeechPanel: View {
    @ObservedObject var speech: ReaderSpeechController
    let bookName: String
    let author: String
    let coverURL: String?
    let artwork: UIImage?
    let chapterTitle: String
    let paragraphCount: Int
    let canPreviousChapter: Bool
    let canNextChapter: Bool
    let multiplier: Double
    let usesSystemVoice: Bool
    let timerRemaining: Int
    let stopsAtChapterEnd: Bool
    let voices: [ReaderVoiceOption]
    let selectedVoiceID: String
    let chrome: ReaderSpeechChrome
    let onClose: () -> Void
    let onPlayPause: () -> Void
    let onPreviousChapter: () -> Void
    let onNextChapter: () -> Void
    let onSeekParagraph: (Int) -> Void
    let onRateChange: (Double) -> Void
    let onSelectTimer: (Int) -> Void
    let onSelectVoice: (String) -> Void
    let onOpenPlayer: () -> Void
    let onOpenRoles: () -> Void
    let onOpenSettings: () -> Void

    private enum Page { case main, highlight }
    @State private var page: Page = .main
    @State private var dragOffset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPlaying: Bool { speech.isSpeaking || (speech.isWaitingForChapter && !speech.isPaused) }

    private var paragraphText: String? {
        guard speech.isActive, paragraphCount > 0 else { return nil }
        if speech.isWaitingForChapter { return "正在准备下一章…" }
        return "段落 \(min(max(speech.currentSegmentIndex + 1, 1), paragraphCount)) / \(paragraphCount)"
    }

    private var timerValue: String {
        if stopsAtChapterEnd { return "本章结束" }
        if timerRemaining > 0 { return "\(timerRemaining) 分钟后" }
        return "关闭"
    }

    private var voiceName: String {
        voices.first { $0.id == selectedVoiceID }?.title ?? "系统默认"
    }

    var body: some View {
        VStack(spacing: 0) {
            grabber
            ZStack {
                if page == .main {
                    mainPage.transition(.move(edge: .leading).combined(with: .opacity))
                } else {
                    ReaderSpeechHighlightPage(chrome: chrome) { setPage(.main) }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .clipped()
        }
        .foregroundStyle(chrome.ink)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .frame(maxWidth: 560)
        .background { chrome.surface(RoundedRectangle(cornerRadius: 34, style: .continuous)) }
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .shadow(color: .black.opacity(chrome.dark ? 0.4 : 0.16), radius: 24, y: 8)
        .contentShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .offset(y: max(dragOffset, 0))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityIdentifier("reader.speechPanel")
    }

    private func setPage(_ value: Page) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88)) { page = value }
    }

    /// 顶上的拖动条：往下拖收起面板（朗读继续，悬浮胶囊回来）。
    private var grabber: some View {
        Capsule()
            .fill(chrome.secondary.opacity(0.45))
            .frame(width: 38, height: 5)
            .frame(maxWidth: .infinity)
            .frame(height: 22)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { dragOffset = $0.translation.height }
                .onEnded { value in
                    if value.translation.height > 90 || value.predictedEndTranslation.height > 220 {
                        onClose()
                    }
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { dragOffset = 0 }
                })
            .accessibilityLabel("收起朗读面板")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onClose() }
    }

    private var mainPage: some View {
        VStack(spacing: 14) {
            header
            ReaderSpeechScrubBar(index: speech.currentSegmentIndex, count: paragraphCount,
                                 enabled: speech.isActive && !speech.isWaitingForChapter && paragraphCount > 1,
                                 chrome: chrome, valueText: paragraphText ?? "", onSeek: onSeekParagraph)
            transport
            rateCard
            settingsCard
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: onOpenPlayer) {
                HStack(spacing: 12) {
                    cover
                    VStack(alignment: .leading, spacing: 3) {
                        Text(chapterTitle.isEmpty ? "朗读" : chapterTitle)
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(1)
                        HStack(spacing: 0) {
                            Text(bookName)
                            if let paragraphText {
                                Text((bookName.isEmpty ? "" : " · ") + paragraphText).fixedSize()
                            }
                        }
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(chrome.secondary)
                        .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("打开全屏播放器")
            Button(action: onClose) {
                Image(systemName: "checkmark")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 50, height: 50)
                    .background { chrome.surface(Circle()) }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("完成")
            .accessibilityIdentifier("reader.speechPanel.done")
        }
    }

    private var cover: some View {
        Group {
            if let artwork {
                Image(uiImage: artwork).resizable().scaledToFill()
            } else {
                BookCoverArtwork(title: bookName, author: author, remoteURL: coverURL, width: 40, height: 56, cornerRadius: 0)
            }
        }
        .frame(width: 40, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }

    private var transport: some View {
        HStack {
            Spacer()
            chapterButton("上一章", symbol: "backward.fill", enabled: canPreviousChapter, action: onPreviousChapter)
            Spacer()
            Button(action: onPlayPause) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(chrome.dark ? Color.black : Color.white)
                    .frame(width: 64, height: 64)
                    .background(Circle().fill(chrome.ink))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? "暂停" : (speech.isActive ? "继续朗读" : "开始朗读"))
            .accessibilityIdentifier("reader.speechPanel.playPause")
            Spacer()
            chapterButton("下一章", symbol: "forward.fill", enabled: canNextChapter, action: onNextChapter)
            Spacer()
        }
    }

    private func chapterButton(_ title: String, symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 20))
                Text(title).font(.system(size: 11))
            }
            .frame(minWidth: 56, minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(title)
    }

    // MARK: 语速

    private var rateCard: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text("语速").font(.system(size: 16, weight: .semibold))
                Spacer(minLength: 4)
                Text(ReaderSpeechRate.label(multiplier).replacingOccurrences(of: "x", with: "×"))
                    .font(.system(size: 16, weight: .semibold))
                    .monospacedDigit()
                HStack(spacing: 0) {
                    stepButton("minus", label: "减慢语速", direction: -1,
                               enabled: multiplier > ReaderSpeechRatePreset.range.lowerBound + 0.01)
                    Rectangle().fill(chrome.secondary.opacity(0.3)).frame(width: 1, height: 18)
                    stepButton("plus", label: "加快语速", direction: 1,
                               enabled: multiplier < ReaderSpeechRatePreset.range.upperBound - 0.01)
                }
                .background(Capsule().fill(chrome.ink.opacity(0.07)))
            }
            .accessibilityElement(children: .contain)
            HStack(spacing: 0) {
                ForEach(ReaderSpeechRatePreset.presets, id: \.self) { preset in
                    let selected = ReaderSpeechRatePreset.matches(preset, multiplier)
                    Button { onRateChange(preset) } label: {
                        Text(ReaderSpeechRate.label(preset).replacingOccurrences(of: "x", with: "×"))
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background {
                                if selected {
                                    Capsule().fill(chrome.dark ? Color.white.opacity(0.22) : Color.white)
                                        .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(Capsule().fill(chrome.ink.opacity(0.07)))
            if usesSystemVoice, multiplier > ReaderSpeechRatePreset.systemVoiceLimit + 0.01 {
                Text("系统语音最快 2×（iOS 限制），需要更快请换在线朗读")
                    .font(.system(size: 11))
                    .foregroundStyle(chrome.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(chrome.cardFill))
    }

    private func stepButton(_ symbol: String, label: String, direction: Int, enabled: Bool) -> some View {
        Button { onRateChange(ReaderSpeechRatePreset.stepped(multiplier, by: direction)) } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 42, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    // MARK: 设置

    private var settingsCard: some View {
        VStack(spacing: 0) {
            Menu {
                Button { onSelectTimer(-1) } label: { check("本章结束", stopsAtChapterEnd) }
                ForEach(ReaderSpeechTimerOption.minutes, id: \.self) { minutes in
                    Button(ReaderSpeechTimerOption.title(minutes)) { onSelectTimer(minutes) }
                }
                Button { onSelectTimer(0) } label: { check("关闭", !stopsAtChapterEnd && timerRemaining == 0) }
            } label: {
                settingRow("定时停止", value: timerValue, accessory: "chevron.up.chevron.down")
            }
            .accessibilityIdentifier("reader.speechPanel.timer")
            divider
            Menu {
                ForEach(groupedVoices, id: \.0) { group, items in
                    Section(group) {
                        ForEach(items) { item in
                            Button { onSelectVoice(item.id) } label: { check(item.title, item.id == selectedVoiceID) }
                        }
                    }
                }
            } label: {
                settingRow("语音源", value: voiceName, accessory: "chevron.up.chevron.down")
            }
            .accessibilityIdentifier("reader.speechPanel.voice")
            divider
            Button(action: onOpenRoles) { settingRow("角色配音", value: "多角色朗读", accessory: "chevron.right") }
                .buttonStyle(.plain)
            divider
            Button { setPage(.highlight) } label: {
                settingRow("高亮与屏幕", value: ReaderSpeechHighlightPage.summary, accessory: "chevron.right")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reader.speechPanel.highlight")
            divider
            Button(action: onOpenSettings) { settingRow("更多朗读设置", value: "", accessory: "chevron.right") }
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(chrome.cardFill))
    }

    private var divider: some View {
        Rectangle().fill(chrome.secondary.opacity(0.18)).frame(height: 0.6)
    }

    private func settingRow(_ title: String, value: String, accessory: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 16)).foregroundStyle(chrome.ink)
            Spacer(minLength: 8)
            Text(value).font(.system(size: 15)).foregroundStyle(chrome.secondary).lineLimit(1)
            Image(systemName: accessory)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(chrome.secondary.opacity(0.8))
        }
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func check(_ title: String, _ selected: Bool) -> some View {
        if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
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
}

/// 朗读进度：本章段落的位置，拖动松手后从那一段读起。两端是「章节开始」「章节结尾」。
struct ReaderSpeechScrubBar: View {
    let index: Int
    let count: Int
    let enabled: Bool
    let chrome: ReaderSpeechChrome
    let valueText: String
    let onSeek: (Int) -> Void
    @State private var scrub: Double?

    private var fraction: Double {
        if let scrub { return scrub }
        guard count > 1 else { return 0 }
        return Double(min(max(index, 0), count - 1)) / Double(count - 1)
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { proxy in
                let knob: CGFloat = 36
                let travel = max(proxy.size.width - knob, 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(chrome.ink.opacity(0.12)).frame(height: 6)
                    Capsule().fill(chrome.ink).frame(width: knob / 2 + travel * fraction, height: 6)
                    Capsule()
                        .fill(Color.white)
                        .frame(width: knob, height: 24)
                        .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
                        .offset(x: travel * fraction)
                }
                .frame(height: proxy.size.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard enabled else { return }
                        scrub = min(max(Double((value.location.x - knob / 2) / travel), 0), 1)
                    }
                    .onEnded { _ in
                        guard enabled, let scrub, count > 1 else { self.scrub = nil; return }
                        onSeek(Int((scrub * Double(count - 1)).rounded()))
                        self.scrub = nil
                    })
            }
            .frame(height: 28)
            .opacity(enabled ? 1 : 0.45)
            HStack {
                Text("章节开始")
                Spacer()
                Text("章节结尾")
            }
            .font(.system(size: 11))
            .foregroundStyle(chrome.secondary)
            .accessibilityHidden(true)
        }
        .accessibilityElement()
        .accessibilityLabel("朗读进度")
        .accessibilityValue(valueText)
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            switch direction {
            case .increment: if index + 1 < count { onSeek(index + 1) }
            case .decrement: if index > 0 { onSeek(index - 1) }
            @unknown default: break
            }
        }
    }
}

/// 面板里的「高亮与屏幕」：朗读高亮开关和颜色（浅色 / 深色主题各一个），朗读时保持亮屏。
struct ReaderSpeechHighlightPage: View {
    let chrome: ReaderSpeechChrome
    let onBack: () -> Void
    @AppStorage(ReaderSpeechKeys.highlightEnabled) private var highlightEnabled = true
    @AppStorage(ReaderSpeechKeys.lightHighlight) private var lightHighlight = ReaderSpeechKeys.defaultLightHighlight
    @AppStorage(ReaderSpeechKeys.darkHighlight) private var darkHighlight = ReaderSpeechKeys.defaultDarkHighlight
    @AppStorage("readAloudWakeLock") private var wakeLock = false

    /// 面板入口右边显示的当前状态。
    static var summary: String {
        UserDefaults.standard.object(forKey: ReaderSpeechKeys.highlightEnabled) as? Bool == false ? "关闭" : "朗读高亮"
    }

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Text("高亮与屏幕").font(.system(size: 16, weight: .semibold))
                HStack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回")
                    Spacer()
                }
            }
            VStack(spacing: 0) {
                Toggle("朗读高亮", isOn: $highlightEnabled).frame(minHeight: 50)
                if highlightEnabled {
                    Rectangle().fill(chrome.secondary.opacity(0.18)).frame(height: 0.6)
                    ColorPicker("高亮颜色（浅色主题）", selection: binding($lightHighlight, fallback: ReaderSpeechKeys.defaultLightHighlight),
                                supportsOpacity: false)
                        .frame(minHeight: 50)
                    Rectangle().fill(chrome.secondary.opacity(0.18)).frame(height: 0.6)
                    ColorPicker("高亮颜色（深色主题）", selection: binding($darkHighlight, fallback: ReaderSpeechKeys.defaultDarkHighlight),
                                supportsOpacity: false)
                        .frame(minHeight: 50)
                }
            }
            .font(.system(size: 16))
            .padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(chrome.cardFill))
            footnote("正在朗读的句段改用这个颜色的文字显示；书源书、TXT、EPUB（含原书排版）和翻页 / 滚动模式都是同一种样式。")
            VStack(spacing: 0) {
                Toggle("朗读时保持屏幕常亮", isOn: $wakeLock).frame(minHeight: 50)
            }
            .font(.system(size: 16))
            .padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(chrome.cardFill))
            footnote("只防止自动锁屏；按电源键仍可锁屏，朗读在后台继续。")
        }
        .tint(Color.accentColor)
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(chrome.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.top, -6)
    }

    private func binding(_ hex: Binding<String>, fallback: String) -> Binding<Color> {
        Binding(
            get: { Color(UIColor(readerHex: hex.wrappedValue) ?? UIColor(readerHex: fallback) ?? .systemRed) },
            set: { hex.wrappedValue = UIColor($0).readerHex.isEmpty ? fallback : UIColor($0).readerHex }
        )
    }
}

// MARK: - 悬浮朗读胶囊

/// 阅读页上的朗读胶囊（仿 Yuedu-reader 阅读页的 now-playing 胶囊，自行实现）：点「朗读」后菜单收起，
/// 左下方浮出一个玻璃胶囊——转动的圆形封面（像唱片，暂停时停住）、暂停 / 继续、停止、收起到屏幕边。
/// 轻点封面打开朗读面板；整条可以拖到别的位置，收起后只在屏幕边留一个小把手，点一下再展开。
struct ReaderSpeechCapsule: View {
    @ObservedObject var speech: ReaderSpeechController
    let bookName: String
    let author: String
    let coverURL: String?
    let artwork: UIImage?
    /// 阅读菜单（底栏）显示中：胶囊抬到底栏上方。
    let barsVisible: Bool
    let chrome: ReaderSpeechChrome
    let onOpenPanel: () -> Void
    let onStop: () -> Void

    @State private var offset = CGSize.zero
    @State private var dragStart: CGSize?
    @State private var lastDragEnded = Date.distantPast
    /// 收起到哪一边（-1 左、1 右），nil 为展开。
    @State private var dockedSide: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let width: CGFloat = 200
    private static let height: CGFloat = 62
    private var isPlaying: Bool { speech.isSpeaking || (speech.isWaitingForChapter && !speech.isPaused) }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let side = dockedSide {
                    handle(side)
                        .position(handlePosition(side, in: proxy.size))
                        .transition(reduceMotion ? .opacity : .move(edge: side < 0 ? .leading : .trailing).combined(with: .opacity))
                } else {
                    capsule(in: proxy.size)
                        .position(position(in: proxy.size))
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86), value: barsVisible)
        .accessibilityIdentifier("reader.speechCapsule")
    }

    // MARK: 位置

    private func restingCenterY(in size: CGSize) -> CGFloat {
        size.height - 150 - Self.height / 2
    }

    /// 底栏出现时，胶囊若落在底栏的范围里就抬到它上面（不改用户拖到的位置，底栏收起后回原处）。
    private func centerY(in size: CGSize) -> CGFloat {
        let y = restingCenterY(in: size) + offset.height
        guard barsVisible else { return y }
        return min(y, size.height - 190 - Self.height / 2)
    }

    private func position(in size: CGSize) -> CGPoint {
        CGPoint(x: 16 + Self.width / 2 + offset.width, y: centerY(in: size))
    }

    private func clamped(_ proposed: CGSize, in size: CGSize) -> CGSize {
        let minX = 10 + Self.width / 2, maxX = size.width - 10 - Self.width / 2
        let minY = Self.height / 2 + 10, maxY = size.height - Self.height / 2 - 10
        let baseX = 16 + Self.width / 2, baseY = restingCenterY(in: size)
        return CGSize(width: min(max(baseX + proposed.width, minX), max(maxX, minX)) - baseX,
                      height: min(max(baseY + proposed.height, minY), max(maxY, minY)) - baseY)
    }

    private func nearestSide(in size: CGSize) -> Int { position(in: size).x < size.width / 2 ? -1 : 1 }

    private func handlePosition(_ side: Int, in size: CGSize) -> CGPoint {
        CGPoint(x: side < 0 ? 22 : size.width - 22, y: centerY(in: size))
    }

    // MARK: 视图

    private func capsule(in size: CGSize) -> some View {
        HStack(spacing: 8) {
            Button { tap(onOpenPanel) } label: {
                ReaderSpeechSpinningCover(isPlaying: isPlaying) { coverFace }
                    .frame(width: 52, height: 52)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("正在朗读《\(bookName)》")
            .accessibilityHint("打开朗读面板")
            .accessibilityIdentifier("reader.speechCapsule.open")
            Button { tap { speech.togglePause() } } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(chrome.secondary)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(chrome.ink.opacity(0.05)))
                    .overlay(Circle().stroke(chrome.secondary.opacity(0.4), lineWidth: 2))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!speech.isActive)
            .accessibilityLabel(isPlaying ? "暂停朗读" : "继续朗读")
            .accessibilityIdentifier("reader.speechCapsule.playPause")
            Button { tap(onStop) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(chrome.secondary)
                    .frame(width: 34, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("停止朗读")
            Button {
                tap {
                    let side = nearestSide(in: size)
                    withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) { dockedSide = side }
                }
            } label: {
                Image(systemName: nearestSide(in: size) < 0 ? "chevron.left" : "chevron.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(chrome.secondary)
                    .frame(width: 30, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起朗读胶囊")
        }
        .padding(.leading, 5)
        .padding(.trailing, 8)
        .frame(width: Self.width, height: Self.height)
        .background { chrome.surface(Capsule()) }
        .clipShape(Capsule())
        .shadow(color: .black.opacity(chrome.dark ? 0.35 : 0.16), radius: 14, y: 6)
        .contentShape(Capsule())
        .simultaneousGesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                if dragStart == nil { dragStart = offset }
                let start = dragStart ?? .zero
                offset = clamped(CGSize(width: start.width + value.translation.width,
                                        height: start.height + value.translation.height), in: size)
            }
            .onEnded { _ in
                dragStart = nil
                lastDragEnded = Date()
            })
    }

    /// 收起后的小把手：一半藏在屏幕边外，露出带箭头的圆角边。
    private func handle(_ side: Int) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) { dockedSide = nil }
        } label: {
            ZStack {
                chrome.surface(Capsule())
                    .frame(width: 44, height: 56)
                    .offset(x: side < 0 ? -22 : 22)
                Image(systemName: side < 0 ? "chevron.right" : "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(chrome.secondary)
                    .offset(x: side < 0 ? -11 : 11)
            }
            .frame(width: 44, height: 56)
            .clipped()
            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("展开朗读胶囊")
        .accessibilityValue(bookName)
    }

    @ViewBuilder private var coverFace: some View {
        if let artwork {
            Image(uiImage: artwork).resizable().scaledToFill()
        } else {
            BookCoverArtwork(title: bookName, author: author, remoteURL: coverURL, width: 52, height: 52, cornerRadius: 0)
        }
    }

    /// 刚拖完时的松手不当作轻点。
    private func tap(_ action: () -> Void) {
        guard Date().timeIntervalSince(lastDragEnded) > 0.2 else { return }
        action()
    }
}

/// 圆形封面，朗读时像唱片一样慢慢转（十秒一圈），暂停时停在当前角度。
struct ReaderSpeechSpinningCover<Face: View>: View {
    let isPlaying: Bool
    @ViewBuilder var face: () -> Face
    @State private var accumulated: Double = 0
    @State private var startedAt = Date()
    private let degreesPerSecond = 36.0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isPlaying)) { context in
            let angle = isPlaying ? accumulated + context.date.timeIntervalSince(startedAt) * degreesPerSecond : accumulated
            disc.rotationEffect(.degrees(angle))
        }
        .onAppear { startedAt = Date() }
        .onChange(of: isPlaying) { playing in
            if playing {
                startedAt = Date()
            } else {
                accumulated += Date().timeIntervalSince(startedAt) * degreesPerSecond
            }
        }
        .accessibilityHidden(true)
    }

    private var disc: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            face()
                .frame(width: side, height: side)
                .clipShape(Circle())
                .overlay(Circle().stroke(Color.black.opacity(0.16), lineWidth: 1))
                .overlay(
                    Circle()
                        .fill(.regularMaterial)
                        .frame(width: side * 0.22, height: side * 0.22)
                        .overlay(Circle().stroke(Color.black.opacity(0.14), lineWidth: 0.5))
                )
        }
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

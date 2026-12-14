@preconcurrency import AVFoundation
import Combine
@preconcurrency import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

private final class IncrementalAudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.legado.tts.stream-loader")
    private let contentType: String?
    private let expectedLength: Int64
    private var data = Data()
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var finished = false
    private var failure: Error?
    private var consumeTask: Task<Void, Never>?

    init(stream: HttpTTSAudioStream) {
        contentType = stream.contentType
        expectedLength = stream.expectedContentLength ?? 0
        super.init()
        consumeTask = Task { [weak self] in
            do {
                for try await chunk in stream.chunks {
                    guard let self else { return }
                    self.queue.async { [weak self] in
                        self?.data.append(chunk)
                        self?.processPendingRequests()
                    }
                }
                self?.queue.async { [weak self] in
                    self?.finished = true
                    self?.processPendingRequests()
                }
            } catch {
                self?.queue.async { [weak self] in
                    self?.failure = error
                    self?.finished = true
                    self?.processPendingRequests()
                }
            }
        }
    }

    deinit { consumeTask?.cancel() }

    func cancel() {
        consumeTask?.cancel()
        queue.async { [weak self] in
            guard let self, !finished else { return }
            failure = CancellationError()
            finished = true
            processPendingRequests()
        }
    }

    func install(on asset: AVURLAsset) {
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        pending.append(loadingRequest)
        processPendingRequests()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        pending.removeAll { $0 === loadingRequest }
    }

    private func processPendingRequests() {
        pending.removeAll { request in
            if let info = request.contentInformationRequest {
                info.contentType = contentType.flatMap { UTType(mimeType: $0)?.identifier }
                info.contentLength = expectedLength
                info.isByteRangeAccessSupported = false
            }
            if let failure {
                request.finishLoading(with: failure)
                return true
            }
            guard let dataRequest = request.dataRequest else {
                if finished { request.finishLoading(); return true }
                return false
            }
            let offset = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            if offset < data.count {
                let requestedEnd = Int(dataRequest.requestedOffset) + dataRequest.requestedLength
                let end = min(data.count, requestedEnd)
                if end > offset { dataRequest.respond(with: data.subdata(in: offset..<end)) }
            }
            let deliveredEnd = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            let requestedEnd = Int(dataRequest.requestedOffset) + dataRequest.requestedLength
            if deliveredEnd >= requestedEnd || finished {
                request.finishLoading()
                return true
            }
            return false
        }
    }
}

/// 朗读设置里的「朗读状态」：阅读页的朗读控制器把当前状态写在这里，设置页（含「我的 › 阅读设置」）都能读到。
@MainActor
final class ReaderSpeechStatus: ObservableObject {
    static let shared = ReaderSpeechStatus()
    @Published private(set) var isSpeaking = false
    @Published private(set) var isPaused = false
    @Published private(set) var engineName = ""

    var label: String {
        if isSpeaking { return engineName.isEmpty ? "朗读中" : "朗读中 · \(engineName)" }
        if isPaused { return "已暂停" }
        return "未开始"
    }

    func update(speaking: Bool, paused: Bool) {
        if isSpeaking != speaking { isSpeaking = speaking }
        if isPaused != paused { isPaused = paused }
    }

    func updateEngine(_ name: String) {
        if engineName != name { engineName = name }
    }
}

/// 朗读设置的存储键（朗读页 / 阅读设置共用）。
enum ReaderSpeechKeys {
    /// 系统 TTS 音调（0.5～2.0，1.0 为正常）。
    static let pitchKey = "ttsPitch"
    /// 在线朗读预加载的段落数（1～10）。
    static let preloadKey = "ttsPreloadCount"
    /// 朗读高亮色（浅色 / 深色阅读主题各一个，十六进制）。
    static let lightHighlight = "ttsHighlightLight"
    static let darkHighlight = "ttsHighlightDark"
    static let highlightEnabled = "ttsHighlightEnabled"
    static let defaultLightHighlight = "FF3B30"
    static let defaultDarkHighlight = "FF9F0A"

    static var pitch: Float {
        let value = UserDefaults.standard.object(forKey: pitchKey) as? Double ?? 1
        return Float(min(max(value, 0.5), 2))
    }

    static var preload: Int {
        let value = UserDefaults.standard.object(forKey: preloadKey) as? Int ?? 3
        return min(max(value, 1), 10)
    }
}

/// 后台朗读的「静音保活」：朗读在逻辑上还在播放、但暂时没有声音输出时（在线朗读下载下一段、两句之间、
/// 等下一章正文）播放一段音量为 0 的循环静音，系统不会把退到后台 / 锁屏的应用挂起，朗读不会读着读着停下。
/// （参考 Yuedu-reader 的思路，自行实现。）
@MainActor
final class SpeechSilenceKeepAlive {
    private var player: AVAudioPlayer?

    /// 1 秒的单声道 16 位 PCM 静音（WAV）。
    private static let silence: Data = {
        let sampleRate: UInt32 = 22_050
        let frameBytes: UInt32 = 2
        let dataSize = sampleRate * frameBytes
        var data = Data()
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(36 + dataSize)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append32(16)
        append16(1)              // PCM
        append16(1)              // 单声道
        append32(sampleRate)
        append32(sampleRate * frameBytes)
        append16(UInt16(frameBytes))
        append16(16)
        data.append(contentsOf: Array("data".utf8))
        append32(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }()

    var isRunning: Bool { player?.isPlaying == true }

    func start() {
        if player == nil, let created = try? AVAudioPlayer(data: Self.silence) {
            created.numberOfLoops = -1
            created.volume = 0
            created.prepareToPlay()
            player = created
        }
        if player?.isPlaying == false { player?.play() }
    }

    func stop() {
        player?.pause()
    }

    /// 媒体服务重置后旧的播放器失效：重建。
    func reset() {
        let running = isRunning
        player?.stop()
        player = nil
        if running { start() }
    }
}

@MainActor
final class ReaderSpeechController: NSObject, ObservableObject, @preconcurrency AVSpeechSynthesizerDelegate, @preconcurrency AVAudioPlayerDelegate {
    /// 应用级的朗读：阅读页、离开阅读页后的后台朗读、锁屏 / 控制中心 / 耳机控制共用这一个，
    /// 关掉阅读页、锁屏、切到别的应用都继续读。设置页的试听用单独的实例（不接管锁屏控制）。
    static let shared = ReaderSpeechController(main: true)

    /// 全局朗读（只有它注册锁屏控制、写「正在播放」信息、更新朗读状态）。
    let isMain: Bool

    @Published private(set) var isSpeaking = false {
        didSet { if isMain { ReaderSpeechStatus.shared.update(speaking: isSpeaking || isWaitingForChapter, paused: isPaused) } }
    }
    @Published private(set) var isPaused = false {
        didSet { if isMain { ReaderSpeechStatus.shared.update(speaking: isSpeaking || isWaitingForChapter, paused: isPaused) } }
    }
    /// 一章读完、正在准备下一章（朗读仍算进行中，锁屏控制和静音保活都在）。
    @Published private(set) var isWaitingForChapter = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var completionCount = 0
    @Published private(set) var currentSegmentIndex = 0
    private var synthesizer = AVSpeechSynthesizer()
    private let httpService = HttpTTSService()
    private let keepAlive = SpeechSilenceKeepAlive()
    private var audioPlayer: AVAudioPlayer?
    private var streamPlayer: AVPlayer?
    private var streamLoader: IncrementalAudioResourceLoader?
    private var streamCompletionToken: NSObjectProtocol?
    private var httpTask: Task<Void, Never>?
    private var httpPrefetchTasks: [Task<Void, Never>] = []
    private var httpSegments: [String] = []
    private var httpSegmentIndex = 0
    private var httpEngine: HttpTTS?
    private var httpRetryCount = 0
    private var systemSegments: [String] = []
    private var systemSegmentIndex = 0
    private var segmentIndexOffset = 0
    private var followsSystemRate = true
    private var speechRate = 5
    private var readByPage = false
    /// 按页朗读（片段序号是页内的，不是段落序号）。
    var readsByPage: Bool { readByPage }
    private var streamsHTTPAudio = true
    private var voiceIdentifier = ""
    private var continuesAcrossChapters = false
    private var notificationTokens: [NSObjectProtocol] = []
    nonisolated(unsafe) private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []
    private var resumesAfterInterruption = false
    private var isChangingSystemSegment = false
    /// 等下一章时按了暂停：下一章到了先不读，继续时再读。
    private var pendingPause = false
    /// 下一章已经准备好、因为暂停还没开始读。
    private var deferredStart = false
    /// 系统语音在当前这段里读到的位置（被系统打断后从这里接着读，不从段首重读）。
    private var systemSpokenOffset = 0
    /// 在线朗读每个片段的最大字数（太长的段落按句子拆开：首句出声更快，也不超过朗读接口的长度限制）。
    private var chunkLimit: Int?
    private var ignoresAudioFocus = false
    private var pausesForPhoneCalls = false
    private var mediaButtonPerNext = false
    private var audioSessionActive = false
    private(set) var bookName = ""
    private(set) var chapterTitle = ""
    private(set) var author = ""
    /// 锁屏进度：本章各片段的字数、当前片段开始播放的时间（暂停时记下已播的秒数）。
    private var segmentLengths: [Int] = []
    private var segmentStartedAt: Date?
    private var segmentPlayedBeforePause: TimeInterval = 0
    /// AI 多角色朗读：每个片段对应的段落序号（同一段被拆成旁白 / 对白多片时共用一个段落序号，用于跟读定位）。
    private var segmentParagraphs: [Int] = []
    /// AI 识别出的片段角色（键是片段序号）。
    private var segmentRoles: [Int: AIRoleAssignment] = [:]
    private var roleTask: Task<Void, Never>?
    private var roleSettings: AIRoleSpeechSettings?
    private var roleGeneration = 0
    /// 试听等场景关闭 AI 角色识别。
    var allowsRoleAnalysis = true
    /// 角色声音可选的在线朗读源（由阅读页传入）。
    var availableHTTPEngines: [HttpTTS] = []
    /// AI 角色识别的状态（识别中 / 失败原因），阅读设置里显示。
    @Published private(set) var roleStatus: String?
    var onNextChapter: (() -> Void)?
    /// 系统语音即将读到的字（段落序号、本片段文字里的范围）。不是 @Published：逐词回调不触发阅读页整页刷新，
    /// 原书排版用它在长段落读到下一页时及时翻页。
    var onSpokenRange: ((Int, NSRange, String) -> Void)?
    var onPreviousChapter: (() -> Void)?
    var onRemoteStop: (() -> Void)?
    /// 一章（或一页）读完、要接着读下一章：直接回调（不经过界面刷新，退到后台 / 关掉阅读页也会调用）。
    var onFinished: (() -> Void)?
    /// 朗读停止（用户停止、读完、出错）。
    var onStopped: (() -> Void)?

    override convenience init() {
        self.init(main: false)
    }

    init(main: Bool) {
        isMain = main
        super.init()
        synthesizer.delegate = self
        observeAudioSession()
        if main { installRemoteCommands() }
    }

    deinit {
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        remoteCommandTargets.forEach { command, target in command.removeTarget(target) }
    }

    func toggle(text: String, continuesAcrossChapters: Bool = false) {
        if isActive {
            stop()
            return
        }
        speak(text, continuesAcrossChapters: continuesAcrossChapters)
    }

    func toggleHTTP(engine: HttpTTS, text: String, continuesAcrossChapters: Bool = false) {
        if isActive {
            stop()
            return
        }
        speakHTTP(engine: engine, text: text, continuesAcrossChapters: continuesAcrossChapters)
    }

    /// 停下当前的声音和任务，清空片段（不关闭音频会话：换章、换声音时马上接着读，后台也不会被挂起）。
    private func resetPlayback() {
        if synthesizer.isSpeaking || synthesizer.isPaused {
            isChangingSystemSegment = true
            synthesizer.stopSpeaking(at: .immediate)
            DispatchQueue.main.async { [weak self] in self?.isChangingSystemSegment = false }
        }
        audioPlayer?.stop()
        audioPlayer = nil
        streamPlayer?.pause()
        streamLoader?.cancel()
        streamPlayer = nil
        streamLoader = nil
        if let streamCompletionToken {
            NotificationCenter.default.removeObserver(streamCompletionToken)
            self.streamCompletionToken = nil
        }
        httpTask?.cancel()
        httpTask = nil
        httpPrefetchTasks.forEach { $0.cancel() }
        httpPrefetchTasks.removeAll()
        roleTask?.cancel()
        roleTask = nil
        roleGeneration += 1
        segmentRoles = [:]
        segmentParagraphs = []
        httpSegments = []
        httpSegmentIndex = 0
        httpEngine = nil
        httpRetryCount = 0
        systemSegments = []
        systemSegmentIndex = 0
        segmentIndexOffset = 0
        segmentLengths = []
        segmentStartedAt = nil
        segmentPlayedBeforePause = 0
        systemSpokenOffset = 0
        deferredStart = false
        continuesAcrossChapters = false
    }

    func stop() {
        let wasActive = isActive
        resetPlayback()
        keepAlive.stop()
        pendingPause = false
        isWaitingForChapter = false
        isSpeaking = false
        isPaused = false
        updateNowPlaying()
        deactivateAudioSession()
        if wasActive { onStopped?() }
    }

    /// 一章读完、正在取下一章：保持音频会话和锁屏信息，播放静音保活，直到下一章开始读（或放弃）。
    func beginWaitingForNextChapter(title: String? = nil) {
        resetPlayback()
        isWaitingForChapter = true
        isSpeaking = false
        isPaused = pendingPause
        if isMain, !pendingPause { keepAlive.start() }
        if let title { chapterTitle = title }
        updateNowPlaying()
    }

    func configure(
        followsSystemRate: Bool,
        speechRate: Int,
        readByPage: Bool,
        streamsHTTPAudio: Bool = true,
        voiceIdentifier: String = "",
        ignoresAudioFocus: Bool = false,
        pausesForPhoneCalls: Bool = false,
        mediaButtonPerNext: Bool = false,
        bookName: String = "",
        chapterTitle: String = "",
        author: String = ""
    ) {
        self.followsSystemRate = followsSystemRate
        self.speechRate = min(max(speechRate, 0), 45)
        self.readByPage = readByPage
        self.streamsHTTPAudio = streamsHTTPAudio
        self.voiceIdentifier = voiceIdentifier
        self.ignoresAudioFocus = ignoresAudioFocus
        self.pausesForPhoneCalls = pausesForPhoneCalls
        self.mediaButtonPerNext = mediaButtonPerNext
        self.bookName = bookName
        self.chapterTitle = chapterTitle
        self.author = author
    }

    /// 后台朗读按段落读（按页朗读要靠阅读页的分页，关掉阅读页后改为按段）。
    func useParagraphSegments() {
        readByPage = false
    }

    /// 换章后更新锁屏上的章节名。
    func updateChapterTitle(_ title: String) {
        guard chapterTitle != title else { return }
        chapterTitle = title
        updateNowPlaying()
    }

    func speak(_ text: String, continuesAcrossChapters: Bool = false, segmentIndexOffset: Int = 0) {
        // 收起播放页后还在放的本地有声书：先暂停（两个声音不能同时放）。
        LocalAudiobookPlayer.shared.pauseForOtherAudio()
        resetPlayback()
        errorMessage = nil
        let holdsPaused = pendingPause && isWaitingForChapter
        pendingPause = false
        isWaitingForChapter = false
        chunkLimit = nil
        activateAudioSession()
        self.continuesAcrossChapters = continuesAcrossChapters
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finishIdle()
            return
        }
        systemSegments = prepareSegments(for: text)
        guard !systemSegments.isEmpty else {
            finishIdle()
            return
        }
        systemSegmentIndex = 0
        segmentLengths = systemSegments.map(\.count)
        if isMain { ReaderSpeechStatus.shared.updateEngine("系统 TTS") }
        self.segmentIndexOffset = max(segmentIndexOffset, 0)
        if holdsPaused {
            holdPausedStart()
            return
        }
        if isMain { keepAlive.start() }
        startPlayback(segments: systemSegments) { controller in
            controller.playCurrentSystemSegment()
        }
    }

    /// 下一章准备好时正处于暂停：记下来，按继续时再开始读。
    private func holdPausedStart() {
        deferredStart = true
        isSpeaking = false
        isPaused = true
        currentSegmentIndex = segmentIndexOffset + paragraphIndex(for: 0)
        updateNowPlaying()
    }

    func speakHTTP(
        engine: HttpTTS,
        text: String,
        continuesAcrossChapters: Bool = false,
        segmentIndexOffset: Int = 0
    ) {
        resetPlayback()
        errorMessage = nil
        let holdsPaused = pendingPause && isWaitingForChapter
        pendingPause = false
        isWaitingForChapter = false
        chunkLimit = 260
        activateAudioSession()
        self.continuesAcrossChapters = continuesAcrossChapters
        httpEngine = engine
        httpSegments = prepareSegments(for: text)
        guard !httpSegments.isEmpty else {
            httpEngine = nil
            finishIdle()
            return
        }
        httpSegmentIndex = 0
        segmentLengths = httpSegments.map(\.count)
        prefetchedThrough = 0
        if isMain { ReaderSpeechStatus.shared.updateEngine(engine.name) }
        self.segmentIndexOffset = max(segmentIndexOffset, 0)
        if holdsPaused {
            holdPausedStart()
            return
        }
        isSpeaking = true
        if isMain { keepAlive.start() }
        startPlayback(segments: httpSegments) { controller in
            controller.playCurrentHTTPSegment()
            controller.prefetchHTTPSegments(from: 1)
        }
    }

    /// 要读的文字是空的（只有图片、空白的页）：接着读下一章（连续朗读时），否则停下。
    private func finishIdle() {
        if continuesAcrossChapters {
            finishNaturally()
        } else {
            stop()
        }
    }

    func prefetchHTTP(engine: HttpTTS, text: String, limit: Int = 10) {
        // AI 多角色朗读开启时，下一章会按角色拆分、换声音，提前按整段预取没有意义。
        if allowsRoleAnalysis, AIRoleSpeechSettings.load().isActive { return }
        let values = Array(segments(for: text).prefix(max(limit, 0)))
        prefetchHTTP(engine: engine, texts: values)
    }

    func pauseOrResume(text: String, continuesAcrossChapters: Bool = false) {
        if isPaused {
            resumePlayback()
        } else if isSpeaking {
            pausePlayback()
        } else if !isWaitingForChapter {
            speak(text, continuesAcrossChapters: continuesAcrossChapters)
        }
    }

    func pauseOrResumeHTTP(engine: HttpTTS, text: String, continuesAcrossChapters: Bool = false) {
        if isPaused || isSpeaking {
            togglePause()
        } else if !isWaitingForChapter {
            speakHTTP(engine: engine, text: text, continuesAcrossChapters: continuesAcrossChapters)
        }
    }

    private func segments(for text: String) -> [String] {
        let values = readByPage ? [ReaderSpeechTextCleaner.cleanPage(text)] : text.components(separatedBy: .newlines)
        return values.map { ReaderSpeechTextCleaner.clean($0) }.filter { !$0.isEmpty }
    }

    /// 拆分朗读片段：AI 多角色朗读开启时把每段的旁白和对白（引号内）拆成独立片段，分别配声音。
    private func prepareSegments(for text: String) -> [String] {
        let settings = allowsRoleAnalysis ? AIRoleSpeechSettings.load() : nil
        roleSettings = settings?.isActive == true ? settings : nil
        segmentRoles = [:]
        // 片段 → 段落按原文的行号对应（只有空白的行不读，但仍占一个段落序号），跟读高亮不会错位。
        guard roleSettings != nil else {
            var values: [String] = []
            var paragraphs: [Int] = []
            let lines = readByPage ? [ReaderSpeechTextCleaner.cleanPage(text)] : text.components(separatedBy: .newlines)
            for (line, raw) in lines.enumerated() {
                let trimmed = ReaderSpeechTextCleaner.clean(raw)
                guard !trimmed.isEmpty else { continue }
                for piece in chunkLimit.map({ ReaderSpeechTextCleaner.chunks(trimmed, limit: $0) }) ?? [trimmed] {
                    values.append(piece)
                    paragraphs.append(readByPage ? 0 : line)
                }
            }
            segmentParagraphs = paragraphs
            return values
        }
        var texts: [String] = []
        var paragraphs: [Int] = []
        for (paragraph, line) in text.components(separatedBy: .newlines).enumerated() {
            let trimmed = ReaderSpeechTextCleaner.clean(line)
            guard !trimmed.isEmpty else { continue }
            for piece in AIRoleText.split(trimmed) {
                texts.append(piece)
                paragraphs.append(readByPage ? 0 : paragraph)
            }
        }
        segmentParagraphs = paragraphs
        return texts
    }

    /// 片段序号 → 段落序号（跟读高亮 / 跳转用）。
    private func paragraphIndex(for segment: Int) -> Int {
        segmentParagraphs.indices.contains(segment) ? segmentParagraphs[segment] : segment
    }

    /// 开始播放：AI 多角色朗读开启时先识别第一批（较小，几秒内返回）再开口，其余批次在播放时并发识别。
    private func startPlayback(segments: [String], play: @escaping @MainActor @Sendable (ReaderSpeechController) -> Void) {
        guard let settings = roleSettings, let endpoint = settings.activeEndpoint else {
            play(self)
            return
        }
        isSpeaking = true
        let store = AIRoleSpeechStore.shared
        for (index, text) in segments.enumerated() {
            if let cached = store.cached(text) { segmentRoles[index] = cached }
        }
        let ranges = AIRoleAnalyzer.batches(
            for: segments,
            limit: endpoint.batchCharacters,
            firstLimit: min(endpoint.batchCharacters, 1_500),
            known: Set(segmentRoles.keys)
        )
        guard let first = ranges.first else {
            play(self)
            return
        }
        roleStatus = "AI 正在识别角色…"
        let analyzer = AIRoleAnalyzer(endpoint: endpoint, apiKey: AIRoleKeychain.key(for: endpoint.id))
        let generation = roleGeneration
        let concurrency = max(endpoint.concurrency, 1)
        roleTask = Task { [weak self] in
            var failure: String?
            do {
                let roles = try await analyzer.analyze(first, in: segments)
                self?.applyRoles(roles, segments: segments, generation: generation)
            } catch is CancellationError {
                return
            } catch {
                failure = error.localizedDescription
            }
            guard let self, !Task.isCancelled, generation == self.roleGeneration else { return }
            self.roleStatus = failure.map { "角色识别失败，本段使用默认声音：\($0)" }
            // 识别期间被暂停（在线朗读）时不自动开口，继续播放时从当前片段开始。
            if self.isSpeaking { play(self) }
            await self.analyzeRemaining(Array(ranges.dropFirst()), segments: segments,
                                        analyzer: analyzer, concurrency: concurrency, generation: generation)
        }
    }

    private func analyzeRemaining(
        _ ranges: [ClosedRange<Int>],
        segments: [String],
        analyzer: AIRoleAnalyzer,
        concurrency: Int,
        generation: Int
    ) async {
        guard !ranges.isEmpty else { return }
        var pending = ranges[...]
        await withTaskGroup(of: [Int: AIRoleAssignment].self) { group in
            var started = 0
            while started < concurrency, let next = pending.popFirst() {
                group.addTask { (try? await analyzer.analyze(next, in: segments)) ?? [:] }
                started += 1
            }
            for await roles in group {
                let current = await self.roleGeneration
                if Task.isCancelled || generation != current {
                    group.cancelAll()
                    return
                }
                await self.applyRoles(roles, segments: segments, generation: generation)
                if let next = pending.popFirst() {
                    group.addTask { (try? await analyzer.analyze(next, in: segments)) ?? [:] }
                }
            }
        }
    }

    private func applyRoles(_ roles: [Int: AIRoleAssignment], segments: [String], generation: Int) {
        guard generation == roleGeneration, !roles.isEmpty else { return }
        var remembered: [String: AIRoleAssignment] = [:]
        for (index, role) in roles where segments.indices.contains(index) {
            segmentRoles[index] = role
            remembered[segments[index]] = role
        }
        AIRoleSpeechStore.shared.remember(remembered)
    }

    /// 系统语音：旁白用阅读设置里的声音；男 / 女角色用 AI 朗读页设置的声音（未设置时自动挑同性别的中文声音，
    /// 没有同性别声音时用音调区分）；同性别不同角色再按名字微调音调。
    private func systemVoice(for role: AIRoleAssignment?) -> (AVSpeechSynthesisVoice?, Float) {
        // 书架长按「角色配音」可以给这本书单独指定旁白声音。
        let bookVoice = AIRoleBookVoice.load(bookName: bookName)
        let base = AVSpeechSynthesisVoice(identifier: bookVoice.narratorVoiceID)
            ?? AVSpeechSynthesisVoice(identifier: voiceIdentifier)
            ?? AVSpeechSynthesisVoice(language: "zh-CN")
        guard let role, let settings = roleSettings, let kind = effectiveKind(role.kind, bookVoice: bookVoice),
              kind != .narrator else { return (base, 1) }
        let variation: Float = settings.variesCharacterPitch ? AIRoleText.pitchVariation(for: role.name) : 1
        switch kind {
        case .male:
            if let voice = AVSpeechSynthesisVoice(identifier: settings.maleVoiceID)
                ?? SpeechVoiceCatalog.automaticVoice(gender: .male, avoiding: base?.identifier) {
                return (voice, variation)
            }
            return (base, 0.82 * variation)
        case .female:
            if let voice = AVSpeechSynthesisVoice(identifier: settings.femaleVoiceID)
                ?? SpeechVoiceCatalog.automaticVoice(gender: .female, avoiding: base?.identifier) {
                return (voice, variation)
            }
            return (base, 1.18 * variation)
        default:
            return (base, variation)
        }
    }

    /// 未识别出性别的角色：按这本书「角色配音 → 未知角色」的设置跟随旁白或用男 / 女声。
    private func effectiveKind(_ kind: AIRoleKind, bookVoice: AIRoleBookVoice) -> AIRoleKind? {
        guard kind == .unknown else { return kind }
        switch bookVoice.unknownMode {
        case "male": return .male
        case "female": return .female
        default: return .narrator
        }
    }

    /// 在线朗读：男 / 女角色可以各用一个朗读源（AI 朗读页设置），未设置时用默认朗读源。
    private func roleEngine(for index: Int) -> HttpTTS? {
        guard let settings = roleSettings, let role = segmentRoles[index],
              let kind = effectiveKind(role.kind, bookVoice: AIRoleBookVoice.load(bookName: bookName)) else { return nil }
        let id: String
        switch kind {
        case .male: id = settings.maleEngineID
        case .female: id = settings.femaleEngineID
        default: return nil
        }
        guard !id.isEmpty else { return nil }
        return availableHTTPEngines.first { String($0.id) == id }
    }

    /// 已经交给预取的最后一个片段序号（「预加载段落」只往后预取这么多段，边读边补）。
    private var prefetchedThrough = -1

    private func prefetchHTTPSegments(from start: Int) {
        guard let engine = httpEngine, start < httpSegments.count else { return }
        let begin = max(start, prefetchedThrough + 1)
        let end = min(httpSegments.count, start + ReaderSpeechKeys.preload)
        guard begin < end else { return }
        prefetchedThrough = end - 1
        let items: [(HttpTTS, String)] = (begin..<end).map { (roleEngine(for: $0) ?? engine, httpSegments[$0]) }
        let rate = speechRate + 5
        let task = Task { [weak self] in
            guard let self else { return }
            for (engine, text) in items {
                guard !Task.isCancelled else { return }
                _ = try? await self.httpService.audio(engine: engine, text: text, speechRate: rate)
            }
        }
        httpPrefetchTasks.append(task)
    }

    // MARK: 音频会话

    /// 长篇朗读的音频会话：.playback + 语音内容；不和其它应用混音时按「长音频」声明（AirPlay、车载显示为有声书）。
    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        if ignoresAudioFocus {
            try? session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers])
        } else if (try? session.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio, options: [])) == nil {
            try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        }
        if (try? session.setActive(true)) != nil { audioSessionActive = true }
        if isMain { UIApplication.shared.beginReceivingRemoteControlEvents() }
    }

    private func deactivateAudioSession() {
        guard audioSessionActive else { return }
        audioSessionActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func pausePlayback() {
        if isWaitingForChapter {
            // 正在取下一章：记下暂停，下一章到了先不读。
            pendingPause = true
            keepAlive.stop()
            isPaused = true
            updateNowPlaying()
            return
        }
        if let audioPlayer, audioPlayer.isPlaying {
            audioPlayer.pause()
        } else if let streamPlayer {
            streamPlayer.pause()
        } else if synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
        } else if httpTask != nil {
            httpTask?.cancel()
            httpTask = nil
        } else if !isSpeaking {
            return
        }
        // 其余情况（AI 角色识别中还没开口）：只记下暂停，识别完不会开口，继续时从当前片段读。
        freezeSegmentClock()
        keepAlive.stop()
        isPaused = true
        isSpeaking = false
        updateNowPlaying()
    }

    private func resumePlayback() {
        activateAudioSession()
        if isWaitingForChapter {
            pendingPause = false
            isPaused = false
            if isMain { keepAlive.start() }
            updateNowPlaying()
            return
        }
        if deferredStart {
            deferredStart = false
            isPaused = false
            if isMain { keepAlive.start() }
            if httpEngine != nil {
                isSpeaking = true
                startPlayback(segments: httpSegments) { controller in
                    controller.playCurrentHTTPSegment()
                    controller.prefetchHTTPSegments(from: 1)
                }
            } else {
                startPlayback(segments: systemSegments) { controller in
                    controller.playCurrentSystemSegment()
                }
            }
            updateNowPlaying()
            return
        }
        if let audioPlayer {
            isSpeaking = audioPlayer.play()
        } else if let streamPlayer {
            streamPlayer.play()
            isSpeaking = true
        } else if synthesizer.isPaused {
            synthesizer.continueSpeaking()
            isSpeaking = true
        } else if httpEngine != nil, httpSegments.indices.contains(httpSegmentIndex) {
            isSpeaking = true
            playCurrentHTTPSegment()
        } else if !systemSegments.isEmpty, systemSegments.indices.contains(systemSegmentIndex) {
            // 系统语音被打断后没法接着读（来电、媒体服务重置）：从这一段读到的地方接着读。
            let segment = systemSegments[systemSegmentIndex] as NSString
            if systemSpokenOffset > 0, systemSpokenOffset < segment.length {
                let rest = segment.substring(from: systemSpokenOffset).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty { systemSegments[systemSegmentIndex] = rest }
            }
            changeSystemSegment(to: systemSegmentIndex)
        } else {
            return
        }
        if isMain { keepAlive.start() }
        isPaused = false
        resumeSegmentClock()
        updateNowPlaying()
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in self?.handleAudioInterruption(type: type, options: options) }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in self?.handleRouteChange(reason: reason) }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleMediaServicesReset() }
        })
    }

    private func handleAudioInterruption(type raw: UInt?, options rawOptions: UInt) {
        guard isActive, let raw,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            if ignoresAudioFocus && !pausesForPhoneCalls { return }
            resumesAfterInterruption = isSpeaking || (isWaitingForChapter && !isPaused)
            if resumesAfterInterruption { pausePlayback() }
        case .ended:
            if ignoresAudioFocus && !pausesForPhoneCalls { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            // 电话、Siri 结束：系统允许时自动接着读（系统语音从被打断的这一段重新读）。
            if resumesAfterInterruption, options.contains(.shouldResume) {
                audioSessionActive = false
                resumePlayback()
            }
            resumesAfterInterruption = false
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reason raw: UInt?) {
        guard let raw,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        // 拔掉耳机 / 蓝牙断开：暂停，免得外放出声（正在取下一章时也记下暂停，下一章不会外放）。
        if isSpeaking || (isWaitingForChapter && !isPaused) { pausePlayback() }
    }

    /// 媒体服务被系统重置（锁屏时音频守护进程重启等）：重建音频会话和播放器，从当前这一段接着读。
    private func handleMediaServicesReset() {
        guard isMain, isActive else { return }
        audioSessionActive = false
        let wasPaused = isPaused
        synthesizer.delegate = nil
        synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        keepAlive.reset()
        audioPlayer = nil
        streamPlayer = nil
        streamLoader = nil
        httpTask?.cancel()
        httpTask = nil
        activateAudioSession()
        if wasPaused { return }
        if httpEngine != nil, httpSegments.indices.contains(httpSegmentIndex) {
            playCurrentHTTPSegment()
        } else if systemSegments.indices.contains(systemSegmentIndex) {
            changeSystemSegment(to: systemSegmentIndex)
        }
        if isWaitingForChapter || isSpeaking { keepAlive.start() }
    }

    // MARK: 锁屏 / 控制中心 / 耳机

    private func installRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.stopCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        addRemoteTarget(center.playCommand) { controller, _ in
            guard controller.isActive else { return .noActionableNowPlayingItem }
            if controller.isPaused { controller.resumePlayback() }
            return .success
        }
        addRemoteTarget(center.pauseCommand) { controller, _ in
            guard controller.isActive else { return .noActionableNowPlayingItem }
            controller.pausePlayback()
            return .success
        }
        addRemoteTarget(center.togglePlayPauseCommand) { controller, _ in
            guard controller.isActive else { return .noActionableNowPlayingItem }
            controller.togglePause()
            return .success
        }
        addRemoteTarget(center.stopCommand) { controller, _ in
            controller.stop()
            controller.onRemoteStop?()
            return .success
        }
        addRemoteTarget(center.nextTrackCommand) { controller, _ in
            guard controller.isActive else { return .noActionableNowPlayingItem }
            controller.skipForward(usesChapterPreference: true)
            return .success
        }
        addRemoteTarget(center.previousTrackCommand) { controller, _ in
            guard controller.isActive else { return .noActionableNowPlayingItem }
            controller.skipBackward(usesChapterPreference: true)
            return .success
        }
        addRemoteTarget(center.changePlaybackPositionCommand) { controller, position in
            guard controller.isActive else { return .noActionableNowPlayingItem }
            controller.seek(toElapsed: position)
            return .success
        }
    }

    /// 锁屏控制的回调线程不固定，而回调要立刻返回结果：在主线程上同步执行。
    private func addRemoteTarget(_ command: MPRemoteCommand,
                                 action: @escaping @MainActor @Sendable (ReaderSpeechController, TimeInterval) -> MPRemoteCommandHandlerStatus) {
        let target = command.addTarget { @Sendable [weak self] event in
            guard let self else { return .noSuchContent }
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime ?? 0
            return Self.performOnMain { action(self, position) }
        }
        remoteCommandTargets.append((command, target))
    }

    nonisolated private static func performOnMain(_ body: @MainActor () -> MPRemoteCommandHandlerStatus) -> MPRemoteCommandHandlerStatus {
        if Thread.isMainThread { return MainActor.assumeIsolated(body) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }

    /// 朗读面板的暂停 / 继续（不重新开始）。
    func togglePause() {
        if isPaused {
            resumePlayback()
        } else if isWaitingForChapter {
            pausePlayback()
        } else if isSpeaking {
            if httpEngine != nil, audioPlayer == nil, streamPlayer == nil {
                httpTask?.cancel()
                httpTask = nil
                freezeSegmentClock()
                keepAlive.stop()
                isSpeaking = false
                isPaused = true
                updateNowPlaying()
            } else {
                pausePlayback()
            }
        }
    }

    var isActive: Bool { isSpeaking || isPaused || isWaitingForChapter }

    /// 朗读面板调语速：系统 TTS 从当前片段按新语速重读；在线朗读从下一段起生效。
    func updateRate(followsSystem: Bool, rate: Int) {
        let clamped = min(max(rate, 0), 45)
        // 面板改语速和设置变化的回调会各调一次：没变就不重读。
        guard followsSystem != followsSystemRate || clamped != speechRate else { return }
        followsSystemRate = followsSystem
        speechRate = clamped
        if !systemSegments.isEmpty, isSpeaking, systemSegments.indices.contains(systemSegmentIndex) {
            // 从这一段读到的地方按新语速接着读，不从段首重读。
            let segment = systemSegments[systemSegmentIndex] as NSString
            if systemSpokenOffset > 0, systemSpokenOffset < segment.length {
                let rest = segment.substring(from: systemSpokenOffset).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty { systemSegments[systemSegmentIndex] = rest }
            }
            changeSystemSegment(to: systemSegmentIndex)
        } else if httpEngine != nil, isSpeaking, httpSegments.indices.contains(httpSegmentIndex) {
            // 在线朗读（参考 Yuedu-reader 的 HTTPTTSEngine.updateRate）：立刻按新语速重新取这一段，
            // 预取的音频语速不对了，从下一段起重新预取。
            httpPrefetchTasks.forEach { $0.cancel() }
            httpPrefetchTasks.removeAll()
            prefetchedThrough = httpSegmentIndex
            stopCurrentHTTPPlayback()
            playCurrentHTTPSegment()
            prefetchHTTPSegments(from: httpSegmentIndex + 1)
        }
        updateNowPlaying()
    }

    /// 封面回调会在系统的后台线程里调用：放在非隔离的静态方法里创建，闭包不继承主线程隔离（否则 Swift 6 会在运行时断言崩溃）。
    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    /// 锁屏 / 控制中心显示的封面。
    var artwork: UIImage? {
        didSet {
            nowPlayingArtwork = artwork.map { Self.makeArtwork($0) }
            updateNowPlaying()
        }
    }
    private var nowPlayingArtwork: MPMediaItemArtwork?

    func nextSegment() {
        guard isSpeaking || isPaused else { return }
        skipForward(usesChapterPreference: false)
    }

    func previousSegment() {
        guard isSpeaking || isPaused else { return }
        skipBackward(usesChapterPreference: false)
    }

    private func playCurrentSystemSegment() {
        guard systemSegments.indices.contains(systemSegmentIndex) else {
            finishNaturally()
            return
        }
        let utterance = AVSpeechUtterance(string: systemSegments[systemSegmentIndex])
        let (voice, pitch) = systemVoice(for: segmentRoles[systemSegmentIndex])
        utterance.voice = voice
        utterance.rate = min(
            max(AVSpeechUtteranceDefaultSpeechRate * rateMultiplier, AVSpeechUtteranceMinimumSpeechRate),
            AVSpeechUtteranceMaximumSpeechRate
        )
        utterance.pitchMultiplier = min(max(pitch * ReaderSpeechKeys.pitch, 0.5), 2)
        systemSpokenOffset = 0
        synthesizer.speak(utterance)
        currentSegmentIndex = segmentIndexOffset + paragraphIndex(for: systemSegmentIndex)
        isSpeaking = true
        isPaused = false
        startSegmentClock()
        updateNowPlaying()
    }

    private var rateMultiplier: Float { followsSystemRate ? 1 : Float(speechRate + 5) / 10 }

    private func skipForward(usesChapterPreference: Bool) {
        if usesChapterPreference && mediaButtonPerNext {
            onNextChapter?()
        } else if httpEngine != nil, httpSegmentIndex + 1 < httpSegments.count {
            moveHTTPSegment(to: httpSegmentIndex + 1)
        } else if !systemSegments.isEmpty, systemSegmentIndex + 1 < systemSegments.count {
            moveSystemSegment(to: systemSegmentIndex + 1)
        } else {
            onNextChapter?()
        }
    }

    private func skipBackward(usesChapterPreference: Bool) {
        if usesChapterPreference && mediaButtonPerNext {
            onPreviousChapter?()
        } else if httpEngine != nil, httpSegmentIndex > 0 {
            moveHTTPSegment(to: httpSegmentIndex - 1)
        } else if !systemSegments.isEmpty, systemSegmentIndex > 0 {
            moveSystemSegment(to: systemSegmentIndex - 1)
        } else {
            onPreviousChapter?()
        }
    }

    private func stopCurrentHTTPPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        streamPlayer?.pause()
        streamLoader?.cancel()
        streamPlayer = nil
        streamLoader = nil
        if let streamCompletionToken {
            NotificationCenter.default.removeObserver(streamCompletionToken)
            self.streamCompletionToken = nil
        }
        httpTask?.cancel()
        httpTask = nil
    }

    private func changeSystemSegment(to index: Int) {
        isChangingSystemSegment = true
        synthesizer.stopSpeaking(at: .immediate)
        systemSegmentIndex = index
        playCurrentSystemSegment()
        DispatchQueue.main.async { [weak self] in self?.isChangingSystemSegment = false }
    }

    // MARK: 锁屏进度（按字数估算）

    /// 每秒大约读几个字（中文语音、正常语速约 4.5 字 / 秒，随语速变化）。
    private var charactersPerSecond: Double { max(4.5 * Double(rateMultiplier), 0.5) }

    private var currentListIndex: Int { httpEngine != nil ? httpSegmentIndex : systemSegmentIndex }

    private func startSegmentClock() {
        segmentPlayedBeforePause = 0
        segmentStartedAt = Date()
    }

    private func freezeSegmentClock() {
        if let started = segmentStartedAt { segmentPlayedBeforePause += Date().timeIntervalSince(started) }
        segmentStartedAt = nil
    }

    private func resumeSegmentClock() {
        if segmentStartedAt == nil { segmentStartedAt = Date() }
    }

    private var estimatedDuration: TimeInterval {
        max(Double(segmentLengths.reduce(0, +)) / charactersPerSecond, 1)
    }

    private var estimatedElapsed: TimeInterval {
        let index = min(max(currentListIndex, 0), segmentLengths.count)
        let before = Double(segmentLengths.prefix(index).reduce(0, +)) / charactersPerSecond
        let length = segmentLengths.indices.contains(index) ? Double(segmentLengths[index]) / charactersPerSecond : 0
        var within = segmentPlayedBeforePause
        if let started = segmentStartedAt { within += Date().timeIntervalSince(started) }
        return min(before + min(within, length), estimatedDuration)
    }

    /// 锁屏拖动进度条：跳到对应的那一段。
    private func seek(toElapsed elapsed: TimeInterval) {
        guard !segmentLengths.isEmpty else { return }
        let target = max(elapsed, 0) * charactersPerSecond
        var total = 0.0
        var index = segmentLengths.count - 1
        for (offset, length) in segmentLengths.enumerated() {
            if total + Double(length) > target { index = offset; break }
            total += Double(length)
        }
        if httpEngine != nil {
            moveHTTPSegment(to: index)
        } else if !systemSegments.isEmpty {
            moveSystemSegment(to: index)
        }
    }

    /// 暂停中（参考 Yuedu-reader 的 seekToSegment）：上一段 / 下一段 / 拖进度只换到那一段、保持暂停，继续时从那一段读。
    private var holdsPausedPosition: Bool { isPaused && !isSpeaking && !isWaitingForChapter && !deferredStart }

    private func moveHTTPSegment(to index: Int) {
        stopCurrentHTTPPlayback()
        httpSegmentIndex = index
        if holdsPausedPosition {
            currentSegmentIndex = segmentIndexOffset + paragraphIndex(for: index)
            updateNowPlaying()
            return
        }
        isPaused = false
        isSpeaking = true
        playCurrentHTTPSegment()
    }

    private func moveSystemSegment(to index: Int) {
        guard holdsPausedPosition else {
            changeSystemSegment(to: index)
            return
        }
        isChangingSystemSegment = true
        synthesizer.stopSpeaking(at: .immediate)
        systemSegmentIndex = index
        systemSpokenOffset = 0
        currentSegmentIndex = segmentIndexOffset + paragraphIndex(for: index)
        updateNowPlaying()
        DispatchQueue.main.async { [weak self] in self?.isChangingSystemSegment = false }
    }

    private func updateNowPlaying() {
        guard isMain else { return }
        guard isActive else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            return
        }
        let title = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let book = bookName.trimmingCharacters(in: .whitespacesAndNewlines)
        var info: [String: Any] = [
            // 换章取下一章时锁屏也写明（参考 Yuedu-reader），不是一段没有声音的空白。
            MPMediaItemPropertyTitle: isWaitingForChapter ? "正在准备下一章…"
                : (title.isEmpty ? (book.isEmpty ? "朗读" : book) : title),
            MPMediaItemPropertyAlbumTitle: book,
            MPMediaItemPropertyArtist: author.isEmpty ? book : author,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: isSpeaking ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if !segmentLengths.isEmpty, !isWaitingForChapter {
            info[MPMediaItemPropertyPlaybackDuration] = estimatedDuration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = estimatedElapsed
            info[MPNowPlayingInfoPropertyPlaybackProgress] = estimatedElapsed / estimatedDuration
        }
        if let nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isSpeaking || isWaitingForChapter ? .playing : .paused
    }

    private func playCurrentHTTPSegment() {
        guard let defaultEngine = httpEngine, httpSegments.indices.contains(httpSegmentIndex) else {
            stop()
            return
        }
        let engine = roleEngine(for: httpSegmentIndex) ?? defaultEngine
        let text = httpSegments[httpSegmentIndex]
        currentSegmentIndex = segmentIndexOffset + paragraphIndex(for: httpSegmentIndex)
        if httpSegmentIndex > 0 { prefetchHTTPSegments(from: httpSegmentIndex + 1) }
        let rate = speechRate + 5
        // 下载这一段的音频时没有声音：静音保活，后台不会被挂起。
        if isMain { keepAlive.start() }
        startSegmentClock()
        updateNowPlaying()
        httpTask?.cancel()
        httpTask = Task { [weak self] in
            guard let self else { return }
            do {
                if streamsHTTPAudio {
                    let stream = try await httpService.audioStream(engine: engine, text: text, speechRate: rate)
                    try Task.checkCancellation()
                    if stream.isIncremental, stream.expectedContentLength ?? 0 > 0 {
                        playIncrementalHTTPStream(stream)
                    } else {
                        var data = Data()
                        for try await chunk in stream.chunks { data.append(chunk) }
                        try Task.checkCancellation()
                        try playBufferedHTTPAudio(data)
                    }
                } else {
                    let audio = try await httpService.audio(engine: engine, text: text, speechRate: rate)
                    try Task.checkCancellation()
                    try playBufferedHTTPAudio(audio.data)
                }
                httpRetryCount = 0
                isPaused = false
                startSegmentClock()
                updateNowPlaying()
                if !isSpeaking { throw CocoaError(.fileReadCorruptFile) }
            } catch is CancellationError {
                return
            } catch {
                // 网络抖动（锁屏后切换网络、弱网）：同一段重试两次再报错。
                if httpRetryCount < 2, !Task.isCancelled, httpEngine != nil {
                    httpRetryCount += 1
                    try? await Task.sleep(nanoseconds: UInt64(httpRetryCount) * 1_200_000_000)
                    guard !Task.isCancelled, httpEngine != nil, !isPaused else { return }
                    playCurrentHTTPSegment()
                    return
                }
                errorMessage = error.localizedDescription
                stop()
            }
        }
    }

    private func playBufferedHTTPAudio(_ data: Data) throws {
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.prepareToPlay()
        audioPlayer = player
        isSpeaking = player.play()
    }

    private func playIncrementalHTTPStream(_ stream: HttpTTSAudioStream) {
        let url = URL(string: "legado-tts-stream://audio/\(UUID().uuidString)")!
        let asset = AVURLAsset(url: url)
        let loader = IncrementalAudioResourceLoader(stream: stream)
        loader.install(on: asset)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        streamLoader = loader
        streamPlayer = player
        streamCompletionToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.incrementalPlayerDidFinish() }
        }
        player.play()
        isSpeaking = true
    }

    private func incrementalPlayerDidFinish() {
        stopCurrentHTTPPlayback()
        httpSegmentIndex += 1
        if httpSegmentIndex < httpSegments.count { playCurrentHTTPSegment() }
        else { finishNaturally() }
    }

    private func prefetchHTTP(engine: HttpTTS, texts: [String]) {
        guard !texts.isEmpty else { return }
        let rate = speechRate + 5
        let task = Task { [weak self] in
            guard let self else { return }
            for text in texts {
                guard !Task.isCancelled else { return }
                _ = try? await self.httpService.audio(engine: engine, text: text, speechRate: rate)
            }
        }
        httpPrefetchTasks.append(task)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard player === audioPlayer else { return }
        audioPlayer = nil
        guard flag else {
            errorMessage = "HTTP TTS 音频播放失败"
            stop()
            return
        }
        httpSegmentIndex += 1
        if httpSegmentIndex < httpSegments.count {
            playCurrentHTTPSegment()
        } else {
            finishNaturally()
        }
    }

    /// 本章（本页）读完：连续朗读时保持会话、静音保活，交给 onFinished 接着读下一章；否则停止。
    private func finishNaturally() {
        let shouldContinue = continuesAcrossChapters
        guard shouldContinue else {
            stop()
            return
        }
        beginWaitingForNextChapter()
        completionCount += 1
        if let onFinished {
            onFinished()
        } else {
            stop()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard synthesizer === self.synthesizer, !isChangingSystemSegment else { return }
        systemSegmentIndex += 1
        if systemSegmentIndex < systemSegments.count { playCurrentSystemSegment() }
        else { finishNaturally() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
                           utterance: AVSpeechUtterance) {
        guard systemSegments.indices.contains(systemSegmentIndex), utterance.speechString == systemSegments[systemSegmentIndex] else { return }
        systemSpokenOffset = characterRange.location
        onSpokenRange?(segmentIndexOffset + paragraphIndex(for: systemSegmentIndex), characterRange, utterance.speechString)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard synthesizer === self.synthesizer, !isChangingSystemSegment else { return }
        guard !synthesizer.isSpeaking, !isWaitingForChapter else { return }
        // 被系统打断（不是我们自己换段、停止；暂停中被系统丢掉的也一样）：当作暂停，可以从这一段接着读。
        if isSpeaking || isPaused, systemSegments.indices.contains(systemSegmentIndex) {
            freezeSegmentClock()
            keepAlive.stop()
            isSpeaking = false
            isPaused = true
            updateNowPlaying()
            return
        }
        isSpeaking = false
        isPaused = false
        updateNowPlaying()
    }
}


/// 朗读前清理正文（不影响显示）：
/// · 正文里的 `<img src="dp:12,{…}">` 段评标记、`<img src="https://…">` 插图，屏幕上画成小气泡 / 插图，
///   但之前原样交给朗读引擎，读出来就是「img src dp 冒号 十二 type cmt…」或一长串网址，听着像广告；
/// · 书源夹带的网址、域名和「请收藏本站 / 最新章节请到… / 手机阅读…」这类推广行，朗读时跳过。
enum ReaderSpeechTextCleaner {
    nonisolated(unsafe) private static let tag = try? NSRegularExpression(pattern: #"<[a-zA-Z/!][^<>]{0,800}>"#)
    nonisolated(unsafe) private static let url = try? NSRegularExpression(
        pattern: #"(https?://|www\.)[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+|[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*\.(com|net|org|cc|cn|info|top|xyz|me|la|tw|co|vip|io)(/[^\s]*)?"#,
        options: [.caseInsensitive])
    nonisolated(unsafe) private static let entity = try? NSRegularExpression(pattern: #"&(nbsp|amp|lt|gt|quot|#\d+);"#)
    private static let adKeywords = [
        "请收藏", "收藏本站", "记住本站", "一秒记住", "天才一秒", "最新章节", "最快更新", "无弹窗", "免费阅读",
        "手机阅读", "手机用户请", "手机版阅读", "本章未完", "点击下一页", "请点击下一页", "加入书签",
        "本站域名", "首发网址", "笔趣阁", "顶点小说", "百度搜索", "请记住",
        "app下载", "下载APP", "关注公众号", "微信公众号"
    ]

    /// 按页朗读：整页一起读，但逐行清理，推广行去掉后再拼回去。
    static func cleanPage(_ page: String) -> String {
        page.components(separatedBy: .newlines).map(clean).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static let skipPromotionsKey = "speech.skipPromotions"
    static let blockWordsKey = "speech.blockWords"
    static let pronunciationsKey = "speech.pronunciations"

    /// 用户的读音修正（参考 Yuedu-reader 的 TTSPronunciation）：每行「原文=读法」，朗读时把原文换成读法，正文显示不变。
    /// 多音字、生僻字、人名地名读错时用，例：「长孙=掌孙」「单于=缠于」「OK=欧开」。
    static var pronunciations: [(word: String, reading: String)] {
        (UserDefaults.standard.string(forKey: pronunciationsKey) ?? "")
            .components(separatedBy: .newlines)
            .compactMap { line in
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
                return (parts[0], parts[1])
            }
            // 长的先换，免得短词把长词拆开。
            .sorted { $0.0.count > $1.0.count }
    }

    /// 用户的朗读屏蔽词（每行一条；regex: 开头为正则）。
    static var blockWords: [String] {
        (UserDefaults.standard.string(forKey: blockWordsKey) ?? "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 太长的段落按句子拆成不超过 `limit` 字的几片（优先在句号、问号、叹号、分号处断，其次逗号），首句出声更快。
    static func chunks(_ text: String, limit: Int) -> [String] {
        let characters = Array(text)
        guard limit > 20, characters.count > limit else { return [text] }
        let strong: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "…", "」", "”"]
        let weak: Set<Character> = ["，", ",", "、", "：", ":"]
        var pieces: [String] = []
        var start = 0
        while characters.count - start > limit {
            let window = start..<(start + limit)
            var cut = window.upperBound
            if let index = characters[window].lastIndex(where: { strong.contains($0) }), index > start + limit / 3 {
                cut = index + 1
            } else if let index = characters[window].lastIndex(where: { weak.contains($0) }), index > start + limit / 3 {
                cut = index + 1
            }
            pieces.append(String(characters[start..<cut]))
            start = cut
        }
        pieces.append(String(characters[start...]))
        return pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    static func clean(_ raw: String) -> String {
        var text = raw
        let skipsPromotions = UserDefaults.standard.object(forKey: skipPromotionsKey) as? Bool ?? true
        // 段评 / 插图标记和 HTML 实体始终不读；网址只在「跳过推广语和网址」开启时去掉。
        for expression in (skipsPromotions ? [tag, url, entity] : [tag, entity]).compactMap({ $0 }) {
            text = expression.stringByReplacingMatches(
                in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: " ")
        }
        for word in blockWords {
            if word.lowercased().hasPrefix("regex:") {
                let pattern = String(word.dropFirst(6))
                if let expression = try? NSRegularExpression(pattern: pattern) {
                    text = expression.stringByReplacingMatches(
                        in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
                }
            } else {
                text = text.replacingOccurrences(of: word, with: "")
            }
        }
        for item in pronunciations {
            text = text.replacingOccurrences(of: item.word, with: item.reading)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        // 短行里带推广词的整行不读；长段落里出现这些词多半是正文，保留。
        if skipsPromotions, text.count <= 60,
           adKeywords.contains(where: { text.range(of: $0, options: .caseInsensitive) != nil }) {
            return ""
        }
        // 只剩标点 / 符号的行不读。
        if text.unicodeScalars.allSatisfy({ CharacterSet.punctuationCharacters.union(.symbols).union(.whitespaces).contains($0) }) {
            return ""
        }
        return text
    }
}

// MARK: - 应用级朗读会话（离开阅读页继续读、全局播放条）

/// 全局播放条重新打开正在朗读的书。
struct ReadAloudReopen: Identifiable {
    let book: Book
    let source: BookSource?
    var id: String { book.bookUrl }
}

/// 应用级的朗读会话：记住正在读哪本书、哪一章，负责「读完一章接着读下一章」（书源 / TXT 用阅读页的同一个正文模型取下一章，
/// 原书排版 EPUB 用同一个排版引擎），关掉阅读页、锁屏、切到后台都继续读，并按读到的段落保存进度；
/// 重新打开这本书时阅读页接过朗读（不中断、不重读）。锁屏封面、睡眠定时、全局播放条都在这里。
@MainActor
final class ReadAloudSession: ObservableObject {
    static let shared = ReadAloudSession()

    let speech = ReaderSpeechController.shared
    /// 原书排版朗读的状态（阅读页和后台共用）：读的是哪个 spine、各段在引擎文字里的范围。
    let epub = EPUBSpeechSession()

    @Published private(set) var book: Book?
    @Published private(set) var source: BookSource?
    @Published private(set) var chapterTitle = ""
    @Published private(set) var artwork: UIImage?
    /// 阅读页已经关掉，朗读还在继续（全局播放条显示）。
    @Published private(set) var isDetached = false
    /// 屏幕上的阅读页数（有阅读页时全局播放条不显示）。
    @Published private(set) var visibleReaders = 0
    @Published private(set) var sleepMinutesRemaining = 0
    /// 定时「本章结束」。
    @Published var stopsAtChapterEnd = false
    /// 全局播放条请求重新打开正在朗读的书。
    @Published var reopenRequest: ReadAloudReopen?

    enum Mode { case text, epub }
    private(set) var mode: Mode = .text
    private var textModel: ReaderViewModel?
    private var narratedChapter = 0
    private var heldReader: EPUBNativeReaderController?
    private weak var bridge: EPUBPaneBridge?
    private weak var library: BookLibraryModel?
    private var rules: [ReplaceRule] = []
    private var engine: HttpTTS?
    private var sleepTask: Task<Void, Never>?
    private var chapterTask: Task<Void, Never>?
    private var artworkKey = ""
    private var lastSavedAt = Date.distantPast
    private var segmentObserver: AnyCancellable?
    /// 阅读页开着、但用户翻到别处在看（暂停跟读）时：阅读页不存它翻到的页，由会话按朗读读到的段落存进度，
    /// 关掉 App 再打开还是停在朗读读到的地方。
    var savesProgressWhileAttached = false {
        didSet { if savesProgressWhileAttached && !oldValue { saveProgress(force: true) } }
    }

    /// 记下每本书朗读读到的段落（App 被关掉后，再点朗读从这一段接着读，而不是从页首重读）。
    private func rememberNarration() {
        guard let book, speech.isActive else { return }
        let index = speech.currentSegmentIndex
        switch mode {
        case .text:
            guard let model = textModel, model.paragraphs.indices.contains(index), !speech.readsByPage else { return }
            ReadAloudResumeStore.save(bookUrl: book.bookUrl, chapter: model.currentIndex, position: model.paragraphs[index].id)
        case .epub:
            guard epub.paragraphs.indices.contains(index) else { return }
            ReadAloudResumeStore.save(bookUrl: book.bookUrl, chapter: epub.spine, position: epub.paragraphs[index].range.location)
        }
    }

    /// 阅读页处理「读完一章 / 一页」（原书排版翻页跟读、按页朗读）；返回 false 时会话自己取下一章。
    var readerFinishHandler: (() -> Bool)?
    /// 按页朗读时关掉阅读页：这一页读完后从这里接着读本章剩下的部分（按页朗读的片段序号不是段落序号）。
    private(set) var pageResumePosition: Int?

    func takePageResumePosition() -> Int? {
        defer { pageResumePosition = nil }
        return pageResumePosition
    }

    private init() {
        speech.onFinished = { [weak self] in self?.handleFinished() }
        speech.onStopped = { [weak self] in self?.handleStopped() }
        segmentObserver = speech.$currentSegmentIndex.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                self?.rememberNarration()
                self?.saveProgress(force: false)
            }
        }
    }

    /// 原书排版的排版引擎：阅读页开着时用它的，关掉后用会话留下的那个。
    var reader: EPUBNativeReaderController? {
        if let live = bridge?.reader {
            // 一直留住最新的那个：阅读页关掉时它可能先于 onDisappear 被释放。
            if heldReader !== live { heldReader = live }
            return live
        }
        return heldReader
    }

    /// 阅读页开始朗读时登记：哪本书、哪种排版、正文模型、朗读引擎（换声音、换章重新开始时也会再登记）。
    func begin(book: Book, source: BookSource?, model: ReaderViewModel?, bridge: EPUBPaneBridge?, epubMode: Bool,
               library: BookLibraryModel, rules: [ReplaceRule], engine: HttpTTS?, chapterTitle: String) {
        pageResumePosition = nil
        if self.book?.bookUrl != book.bookUrl {
            // 换了一本书朗读：放开上一本留下的正文模型 / 排版引擎。
            heldReader = nil
            textModel = nil
            isDetached = false
            stopsAtChapterEnd = false
        }
        self.book = book
        self.source = source
        if let model {
            textModel = model
            narratedChapter = model.currentIndex
        }
        if let bridge {
            self.bridge = bridge
            if let live = bridge.reader { heldReader = live }
        }
        mode = epubMode ? .epub : .text
        self.library = library
        self.rules = rules
        self.engine = engine
        updateChapterTitle(chapterTitle)
        loadArtwork(for: book)
    }

    func updateChapterTitle(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if chapterTitle != trimmed { chapterTitle = trimmed }
        speech.updateChapterTitle(trimmed)
    }

    // MARK: 阅读页出现 / 关掉

    /// 阅读页出现：正在后台朗读同一本书时接过朗读（返回 true，阅读页不要重新开始）。
    @discardableResult
    func readerAppeared(bookUrl: String, model: ReaderViewModel?, bridge: EPUBPaneBridge?) -> Bool {
        visibleReaders += 1
        guard speech.isActive, isDetached, book?.bookUrl == bookUrl else { return false }
        isDetached = false
        if let model, mode == .text {
            // 新阅读页的正文模型接着取下一章；它打开的章节和正在读的不同时翻到正在读的那一章。
            if model.currentIndex != narratedChapter {
                let index = speech.currentSegmentIndex
                let position = textModel.flatMap { old in old.paragraphs.indices.contains(index) ? old.paragraphs[index].id : nil } ?? 0
                model.select(index: narratedChapter, position: position)
            }
            textModel = model
            // 后台正在取下一章时重新打开了书：原来等的是旧模型，换成新模型接着等，不会一直「正在准备下一章」。
            if speech.isWaitingForChapter, chapterTask != nil { speakWhenReady(model) }
        }
        if let bridge { self.bridge = bridge }
        return true
    }

    /// 阅读页关掉：正在朗读时不停，转到后台继续读（留住正文模型 / 排版引擎取下一章），锁屏上一章 / 下一章由会话处理。
    func readerDisappeared(bookUrl: String, pageEnd: Int? = nil) {
        visibleReaders = max(visibleReaders - 1, 0)
        guard book?.bookUrl == bookUrl else { return }
        readerFinishHandler = nil
        guard speech.isActive else { return }
        if mode == .text, let pageEnd { pageResumePosition = pageEnd }
        if mode == .epub, let live = bridge?.reader { heldReader = live }
        isDetached = true
        speech.useParagraphSegments()
        speech.onSpokenRange = nil
        speech.onRemoteStop = nil
        speech.onNextChapter = { [weak self] in self?.moveChapter(1) }
        speech.onPreviousChapter = { [weak self] in self?.moveChapter(-1) }
        // 关掉阅读页时正好在等下一章（按页朗读由阅读页取章）：会话接过来，读好后从章首接着读。
        if speech.isWaitingForChapter, mode == .text, let model = textModel {
            speakWhenReady(model)
        }
        saveProgress(force: true)
    }

    /// 等这一章读好后从章首接着读（取章时换了正文模型，比如重新打开了阅读页，就用新的模型重新等）。
    private func speakWhenReady(_ model: ReaderViewModel) {
        chapterTask?.cancel()
        let rules = model.usesReplaceRules ? self.rules : []
        chapterTask = Task { [weak self] in
            let ready = await Self.waitForContent(model, rules: rules)
            guard let self, !Task.isCancelled, self.textModel === model, self.speech.isWaitingForChapter else { return }
            guard ready else {
                self.speech.stop()
                return
            }
            self.speakText(model: model, from: 0)
        }
    }

    /// 全局播放条：回到正在朗读的书。
    func reopen() {
        guard let book else { return }
        reopenRequest = ReadAloudReopen(book: book, source: source)
    }

    // MARK: 接着读下一章

    private func handleFinished() {
        if !isDetached, let readerFinishHandler, readerFinishHandler() { return }
        // 按页朗读时关掉了阅读页：这一页读完后接着读本章剩下的部分（按段落），不跳过本章。
        if isDetached, mode == .text, let model = textModel, let position = takePageResumePosition() {
            if position < model.content.utf16.count {
                speakText(model: model, from: position)
                return
            }
        }
        if stopsAtChapterEnd {
            // 定时「本章结束」：读完这一章就停。
            stopsAtChapterEnd = false
            speech.stop()
            return
        }
        switch mode {
        case .text: advanceText(direction: 1, explicit: false)
        case .epub: advanceEPUB(direction: 1, explicit: false)
        }
    }

    /// 上一章 / 下一章（锁屏、耳机、后台朗读时的切章）。
    func moveChapter(_ direction: Int) {
        switch mode {
        case .text: advanceText(direction: direction, explicit: true)
        case .epub: advanceEPUB(direction: direction, explicit: true)
        }
    }

    private func advanceText(direction: Int, explicit: Bool) {
        guard let model = textModel else {
            speech.stop()
            return
        }
        let canMove = direction < 0 ? model.canGoPrevious : model.canGoNext
        guard canMove else {
            // 全书读完。
            if !explicit { speech.stop() }
            return
        }
        speech.beginWaitingForNextChapter()
        if direction < 0 { model.goPrevious() } else { model.goNext() }
        narratedChapter = model.currentIndex
        updateChapterTitle(model.title)
        speakWhenReady(model)
    }

    /// 等正文模型把当前章读好（阅读页开着时它可能也在读同一章）。
    static func waitForContent(_ model: ReaderViewModel, rules: [ReplaceRule]) async -> Bool {
        await model.load(rules: rules, prefetchNextChapter: true)
        var waited = 0
        while model.content.isEmpty, model.isLoading, waited < 600, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
        if model.content.isEmpty, !model.isLoading, !Task.isCancelled {
            await model.load(rules: rules, prefetchNextChapter: true)
        }
        return !model.content.isEmpty
    }

    /// 从本章某个位置读到章末（在线朗读预取下一章开头）。
    private func speakText(model: ReaderViewModel, from position: Int) {
        updateChapterTitle(model.title)
        let paragraphs = model.paragraphs
        let start = paragraphs.lastIndex(where: { $0.id <= position }) ?? 0
        let lines = paragraphs.indices.contains(start) ? paragraphs[start...].map(\.text) : []
        let text = lines.isEmpty ? model.content : lines.joined(separator: "\n")
        if let engine {
            speech.speakHTTP(engine: engine, text: text, continuesAcrossChapters: true, segmentIndexOffset: start)
            prefetchNextText(model: model, engine: engine)
        } else {
            speech.speak(text, continuesAcrossChapters: true, segmentIndexOffset: start)
        }
        saveProgress(force: true)
    }

    private func prefetchNextText(model: ReaderViewModel, engine: HttpTTS) {
        let rules = model.usesReplaceRules ? self.rules : []
        Task { [weak self] in
            guard let content = await model.nextSpeechContent(rules: rules), let self, self.engine?.id == engine.id else { return }
            self.speech.prefetchHTTP(engine: engine, text: content, limit: 10)
        }
    }

    private func advanceEPUB(direction: Int, explicit: Bool) {
        guard let reader else {
            speech.stop()
            return
        }
        guard let next = reader.nextReadableSpine(after: epub.spine, direction: direction < 0 ? -1 : 1) else {
            if !explicit { speech.stop() }
            return
        }
        speech.beginWaitingForNextChapter()
        startEPUB(at: EPUBReadingPosition(spine: next, offset: 0), reader: reader)
    }

    /// 原书排版：从某个位置读到这个文件结尾（关掉阅读页后由会话自己接着读）。
    func startEPUB(at position: EPUBReadingPosition, reader: EPUBNativeReaderController) {
        let paragraphs = reader.speechParagraphs(from: position)
        guard !paragraphs.isEmpty else {
            speech.stop()
            return
        }
        epub.spine = position.spine
        epub.paragraphs = paragraphs.map { EPUBSpeechSession.Paragraph(text: $0.text, range: $0.range) }
        epub.currentIndex = 0
        updateChapterTitle(reader.speechProgress(spine: position.spine, offset: position.offset).title)
        let text = paragraphs.map { $0.text }.joined(separator: "\n")
        if let engine {
            speech.speakHTTP(engine: engine, text: text, continuesAcrossChapters: true, segmentIndexOffset: 0)
            prefetchNextEPUB(reader: reader, after: position.spine, engine: engine)
        } else {
            speech.speak(text, continuesAcrossChapters: true, segmentIndexOffset: 0)
        }
        saveProgress(force: true)
    }

    /// 在线朗读：提前下载下一个文件开头几段的音频，换章不等网络。
    func prefetchNextEPUB(reader: EPUBNativeReaderController, after spine: Int, engine: HttpTTS) {
        guard let next = reader.nextReadableSpine(after: spine) else { return }
        let text = reader.speechParagraphs(from: EPUBReadingPosition(spine: next, offset: 0)).prefix(10).map { $0.text }.joined(separator: "\n")
        guard !text.isEmpty else { return }
        speech.prefetchHTTP(engine: engine, text: text, limit: 10)
    }

    // MARK: 进度

    /// 后台朗读时按读到的段落保存进度（每隔几秒一次；换章、关掉阅读页、停止时立即保存），重新打开书就停在这里。
    private func saveProgress(force: Bool) {
        guard isDetached || savesProgressWhileAttached, let book, let library else { return }
        // 按页朗读：片段序号不是段落序号，阅读页关掉时已经存了这一页，不用段落位置覆盖。
        if mode == .text, pageResumePosition != nil { return }
        guard force || Date().timeIntervalSince(lastSavedAt) > 8 else { return }
        let index = speech.currentSegmentIndex
        switch mode {
        case .text:
            guard let model = textModel, let chapter = model.currentChapter else { return }
            let position = model.paragraphs.indices.contains(index) ? model.paragraphs[index].id : 0
            lastSavedAt = Date()
            Task { await library.updateProgress(for: book, chapter: chapter, position: position) }
        case .epub:
            guard let reader else { return }
            if epub.paragraphs.indices.contains(index) { epub.currentIndex = index }
            let offset = epub.paragraphs.indices.contains(index) ? epub.paragraphs[index].range.location : 0
            let info = reader.speechProgress(spine: epub.spine, offset: offset)
            guard let chapter = info.chapter, let json = info.json else { return }
            lastSavedAt = Date()
            Task { await library.updateProgress(for: book, chapter: chapter, epubLocation: json) }
        }
    }

    private func handleStopped() {
        chapterTask?.cancel()
        chapterTask = nil
        defer { pageResumePosition = nil }
        guard isDetached else {
            if bridge?.reader != nil { heldReader = nil }
            return
        }
        saveProgress(force: true)
        isDetached = false
        // 关掉的阅读页不再需要：放开它的排版引擎和正文模型。
        heldReader = nil
        textModel = nil
        speech.onNextChapter = nil
        speech.onPreviousChapter = nil
    }

    // MARK: 睡眠定时

    /// 定时关闭（分钟）：暂停时不计时；朗读停止后清零。关掉阅读页后照样生效。
    func startSleepTimer(minutes: Int) {
        sleepTask?.cancel()
        sleepMinutesRemaining = max(minutes, 0)
        guard sleepMinutesRemaining > 0 else { return }
        sleepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled, let self else { return }
                if !self.speech.isActive {
                    self.sleepMinutesRemaining = 0
                    return
                }
                if !self.speech.isPaused { self.sleepMinutesRemaining -= 1 }
                if self.sleepMinutesRemaining <= 0 {
                    self.sleepMinutesRemaining = 0
                    self.speech.stop()
                    return
                }
            }
        }
    }

    func cancelSleepTimer() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepMinutesRemaining = 0
    }

    // MARK: 封面

    /// 锁屏 / 控制中心 / 全局播放条的封面：书的封面（内嵌、本地文件、网络，本地 EPUB 从书里取），都没有时画一张书名封面。
    private func loadArtwork(for book: Book) {
        let key = book.bookUrl + "|" + (book.displayCoverUrl ?? "")
        if key == artworkKey {
            if let artwork, speech.artwork !== artwork { speech.artwork = artwork }
            return
        }
        artworkKey = key
        let placeholder = ReadAloudArtwork.placeholder(title: book.name, author: book.author)
        artwork = placeholder
        speech.artwork = placeholder
        let cover = book.displayCoverUrl
        let bookUrl = book.bookUrl
        Task { [weak self] in
            let image = await ReadAloudArtwork.load(cover: cover, bookUrl: bookUrl)
            guard let self, self.artworkKey == key, let image else { return }
            self.artwork = image
            self.speech.artwork = image
        }
    }
}

/// 朗读封面的读取和占位封面。
@MainActor
enum ReadAloudArtwork {
    static func load(cover: String?, bookUrl: String) async -> UIImage? {
        if let cover = cover?.trimmingCharacters(in: .whitespacesAndNewlines), !cover.isEmpty {
            if cover.hasPrefix("data:") {
                if let image = CoverImageCache.shared.inlineImage(for: cover) { return image }
            } else if cover.hasPrefix("/") || cover.lowercased().hasPrefix("file:") {
                let path = cover.lowercased().hasPrefix("file:") ? (URL(string: cover)?.path ?? "") : cover
                if let image = UIImage(contentsOfFile: path) { return image }
            } else if let request = CoverRequest(address: cover) {
                if let image = await CoverImageCache.shared.image(for: request) { return image }
            }
        }
        // 本地 EPUB 没有记下封面：从书里取。
        if let url = URL(string: bookUrl), url.isFileURL, url.pathExtension.lowercased() == "epub" {
            return await Task.detached(priority: .utility) { () -> UIImage? in
                guard let publication = try? EPUBPublication(url: url), let path = publication.coverImagePath,
                      let image = publication.image(at: path, maxPixel: 800) else { return nil }
                return UIImage(cgImage: image)
            }.value
        }
        return nil
    }

    /// 没有封面的书：书名 + 作者的封面（锁屏上不会空着）。
    static func placeholder(title: String, author: String) -> UIImage {
        let size = CGSize(width: 600, height: 800)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor(red: 0.23, green: 0.30, blue: 0.40, alpha: 1).cgColor,
                          UIColor(red: 0.09, green: 0.11, blue: 0.15, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width * 0.3, y: size.height), options: [])
            }
            UIColor.white.withAlphaComponent(0.18).setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 22, height: size.height))
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byWordWrapping
            let name = title.isEmpty ? "朗读" : title
            (name as NSString).draw(with: CGRect(x: 70, y: 230, width: 470, height: 300),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: [.font: UIFont.systemFont(ofSize: 62, weight: .semibold),
                                                 .foregroundColor: UIColor.white, .paragraphStyle: style], context: nil)
            if !author.isEmpty {
                (author as NSString).draw(with: CGRect(x: 70, y: 580, width: 470, height: 60),
                                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                          attributes: [.font: UIFont.systemFont(ofSize: 32, weight: .regular),
                                                       .foregroundColor: UIColor.white.withAlphaComponent(0.75), .paragraphStyle: style],
                                          context: nil)
            }
        }
    }
}

/// 全局播放条：关掉阅读页后朗读还在继续时，悬在底栏上方：封面、书名、章节，暂停 / 继续、下一段、停止，轻点回到书里。
struct ReadAloudMiniPlayer: View {
    @ObservedObject private var session = ReadAloudSession.shared
    @ObservedObject private var speech = ReaderSpeechController.shared
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel

    private var isVisible: Bool { session.isDetached && session.visibleReaders == 0 && speech.isActive && session.book != nil }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if isVisible, let book = session.book {
                bar(book)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 62)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: isVisible)
        .fullScreenCover(item: $session.reopenRequest) { request in
            ReadingNavigationStack {
                BookshelfReadView(book: library.books.first(where: { $0.bookUrl == request.book.bookUrl }) ?? request.book,
                                  source: request.source)
            }
            .environmentObject(library)
            .environmentObject(sourceLibrary)
            .environmentObject(replaceRules)
            .environmentObject(activity)
        }
    }

    private func bar(_ book: Book) -> some View {
        HStack(spacing: 10) {
            Button { session.reopen() } label: {
                HStack(spacing: 10) {
                    Group {
                        if let artwork = session.artwork {
                            Image(uiImage: artwork).resizable().scaledToFill()
                        } else {
                            Color.secondary.opacity(0.2)
                        }
                    }
                    .frame(width: 38, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(speech.isWaitingForChapter ? "正在准备下一章…" : (session.chapterTitle.isEmpty ? "朗读中" : session.chapterTitle))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("正在朗读《\(book.name)》\(session.chapterTitle)，轻点回到书里")
            Button { speech.togglePause() } label: {
                Image(systemName: speech.isPaused ? "play.fill" : "pause.fill")
                    .font(.title3)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(speech.isPaused ? "继续朗读" : "暂停朗读")
            Button { speech.nextSegment() } label: {
                Image(systemName: "forward.fill")
                    .font(.body)
                    .frame(width: 34, height: 40)
            }
            .buttonStyle(.plain)
            .disabled(speech.isWaitingForChapter)
            .accessibilityLabel("下一段")
            Button { speech.stop() } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .frame(width: 30, height: 40)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("停止朗读")
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        .accessibilityIdentifier("readAloud.miniPlayer")
    }
}


/// 每本书朗读读到哪里（普通排版：章节序号 + 字符位置；原书排版：spine + 偏移）。存在 UserDefaults，App 关掉后还在。
enum ReadAloudResumeStore {
    private static func key(_ bookUrl: String) -> String { "readAloud.resume." + bookUrl }

    static func save(bookUrl: String, chapter: Int, position: Int) {
        guard !bookUrl.isEmpty else { return }
        UserDefaults.standard.set([chapter, position], forKey: key(bookUrl))
    }

    static func load(bookUrl: String) -> (chapter: Int, position: Int)? {
        guard let values = UserDefaults.standard.array(forKey: key(bookUrl)) as? [Int], values.count == 2 else { return nil }
        return (values[0], values[1])
    }
}

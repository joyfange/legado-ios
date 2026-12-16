import AVFoundation
import AVKit
import Combine
import MediaPlayer
import SwiftUI
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

// MARK: - 本地有声书播放器
//
// 导入的音频文件（mp3 / m4a / m4b / aac / flac / wav）和装着音频的压缩包。参考 Yuedu-reader 的有声书：
// 一章一个音频（压缩包），或按 m4b 的章节标记分章；进度按章 + 章内秒数记进书架，下次从这里接着听。
// 锁屏、控制中心、耳机可以播放 / 暂停、上一章 / 下一章、快进快退、拖动进度；锁屏和切到后台时继续播放
// （Info.plist 已有后台音频）。播放器是全应用共用的一个：收起播放页后接着放，底栏上方显示迷你播放条
// （和 Yuedu 的 NowPlayingPopup 一样），在迷你播放条上停止或打开别的有声书时才停下并保存进度。
// 播放模式（顺序 / 单章循环 / 随机 / 列表循环）、按书跳过片头片尾、自定义倍速和睡眠时长、快进按钮可选也参考 Yuedu。

@MainActor
final class LocalAudiobookPlayer: ObservableObject {
    /// 全应用共用：收起播放页后接着放（迷你播放条、锁屏控制都是它）。
    static let shared = LocalAudiobookPlayer()

    /// 正在放的书（播放器关着时为 nil）。
    @Published private(set) var book: Book?
    /// 打开着的播放页数量：为 0 且还在放时显示迷你播放条。
    @Published var visiblePages = 0
    /// 迷你播放条上轻点：重新打开播放页。
    @Published var reopenRequest: LocalAudiobookReopenRequest?
    @Published private(set) var chapters: [LocalAudiobookChapter] = []
    @Published private(set) var currentIndex = 0
    /// 这一章里播到第几秒、这一章多长。
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = true
    @Published private(set) var errorMessage: String?
    @Published private(set) var artwork: UIImage?
    @Published private(set) var sleepMinutesRemaining = 0
    /// 定时「本章结束」。
    @Published var stopsAtChapterEnd = false
    @Published var rate: Float = LocalAudiobookPlayer.storedRate {
        didSet {
            UserDefaults.standard.set(Double(rate), forKey: Self.rateKey)
            if isPlaying { player.rate = rate }
            updateNowPlaying()
        }
    }

    static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    /// 自定义倍速的范围（滑杆每格 0.05×）。
    static let rateRange: ClosedRange<Float> = 0.5...3
    private static let rateKey = "localAudiobookRate"
    private static let playModeKey = "localAudiobookPlayMode"

    /// 一章放完后怎么接（所有有声书共用）。
    @Published var playMode: LocalAudiobookPlayMode = LocalAudiobookPlayer.storedPlayMode {
        didSet { UserDefaults.standard.set(playMode.rawValue, forKey: Self.playModeKey) }
    }
    /// 这本书跳过的片头、片尾秒数（按书存）。
    @Published private(set) var openingCredits = 0
    @Published private(set) var closingCredits = 0
    /// 这一章的片尾已经处理过（跳过时不再重复触发）。
    private var closingHandledIndex: Int?

    private static var storedPlayMode: LocalAudiobookPlayMode {
        LocalAudiobookPlayMode(rawValue: UserDefaults.standard.integer(forKey: playModeKey)) ?? .listEndStop
    }
    private static var storedRate: Float {
        let value = UserDefaults.standard.double(forKey: rateKey)
        return value > 0 ? Float(value) : 1
    }

    /// 保存进度：哪本书、第几章、这一章的标题、章内毫秒数。
    var onSaveProgress: ((Book, Int, String, Int) -> Void)?

    private let player = AVPlayer()
    private var fileURL: URL?
    private var isArchive = false
    private var loadedFileURL: URL?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var lastSavedAt = Date.distantPast
    private var loadGeneration = 0
    private var sleepTask: Task<Void, Never>?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    @Published private(set) var isClosed = true
    private var openGeneration = 0
    /// 用户要它在放（按了播放、换章接着放）。电话、Siri 打断结束后只有这时才自动接着放；
    /// 用户暂停、定时关闭、拔掉耳机后不接着放。
    private var intendsToPlay = false
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    // MARK: 在线有声书（音频书源）

    /// 音频书源的书：一章一个音频，播放地址由书源的正文规则给出（参考 Yuedu-reader 的有声书：
    /// 章节地址按正文规则解析成音频流，带着书源的请求头交给播放器）。
    struct OnlineAudiobook {
        let source: BookSource
        /// 播放器里的第 i 章就是这里的第 i 项（已去掉卷名）。
        let chapters: [BookChapter]
    }

    private(set) var online: OnlineAudiobook?
    var isOnline: Bool { online != nil }
    /// 解析好的播放地址（只在这次播放里有效：不少音频地址带有时效签名）。
    private var streamCache: [Int: OnlineAudioStream] = [:]
    private var streamTasks: [Int: Task<OnlineAudioStream, Error>] = [:]

    /// 书的第几章（目录里的序号，含卷名）对应播放器里的第几章。
    func playerIndex(forBookChapter index: Int) -> Int {
        guard let online else { return index }
        if let exact = online.chapters.firstIndex(where: { $0.index == index }) { return exact }
        return online.chapters.lastIndex(where: { $0.index < index }) ?? 0
    }

    /// 播放器里的第几章对应的目录章节（在线有声书保存进度用）。
    func onlineChapter(atPlayerIndex index: Int) -> BookChapter? {
        guard let online, online.chapters.indices.contains(index) else { return nil }
        return online.chapters[index]
    }

    /// 打开音频书源的一本书：目录已经由书籍详情 / 书架读好。`chapter` 是目录里的序号。
    func openOnline(book: Book, source: BookSource, chapters bookChapters: [BookChapter], chapter: Int, positionMs: Int) {
        if !isClosed, self.book?.bookUrl != book.bookUrl { close() }
        let playable = bookChapters.filter { !$0.isVolume }
        if self.book?.bookUrl != book.bookUrl || online == nil {
            artwork = nil
            nowPlayingArtwork = nil
            currentIndex = 0
            elapsed = 0
            duration = 0
            streamCache = [:]
        }
        for task in streamTasks.values { task.cancel() }
        streamTasks = [:]
        isClosed = false
        let credits = LocalAudiobook.credits(forBookURL: book.bookUrl)
        openingCredits = credits.opening
        closingCredits = credits.closing
        closingHandledIndex = nil
        openGeneration &+= 1
        self.book = book
        fileURL = nil
        loadedFileURL = nil
        isArchive = false
        online = OnlineAudiobook(source: source, chapters: playable)
        chapters = playable.map { LocalAudiobookChapter(title: $0.title) }
        errorMessage = nil
        guard !playable.isEmpty else {
            isLoading = false
            errorMessage = "目录里没有可以播放的章节"
            return
        }
        isLoading = true
        if ReaderSpeechController.shared.isActive { ReaderSpeechController.shared.stop() }
        activateAudioSession()
        installObservers()
        installRemoteCommands()
        loadOnlineArtwork(book: book, source: source)
        load(chapter: playerIndex(forBookChapter: chapter), at: Double(max(positionMs, 0)) / 1_000, play: true)
    }

    /// 这一章的播放地址：先看这次已经解析过的，同一章同时只解析一次。
    private func onlineStream(for index: Int) async throws -> OnlineAudioStream {
        if let cached = streamCache[index] { return cached }
        guard let online, let book, online.chapters.indices.contains(index) else {
            throw OnlineAudioError(message: "找不到这一章")
        }
        let task: Task<OnlineAudioStream, Error>
        if let running = streamTasks[index] {
            task = running
        } else {
            let chapter = online.chapters[index]
            let source = online.source
            task = Task { try await Self.resolveStream(book: book, chapter: chapter, source: source) }
            streamTasks[index] = task
        }
        do {
            let stream = try await task.value
            streamTasks[index] = nil
            if self.online != nil, self.book?.bookUrl == book.bookUrl { streamCache[index] = stream }
            return stream
        } catch {
            streamTasks[index] = nil
            throw error
        }
    }

    /// 按书源的正文规则取这一章的音频地址，带上书源的请求头（User-Agent、Referer、Cookie、登录头）。
    nonisolated static func resolveStream(book: Book, chapter: BookChapter, source: BookSource) async throws -> OnlineAudioStream {
        let report = await NetworkBookService().loadMediaContent(book: book, chapter: chapter, source: source)
        try Task.checkCancellation()
        var headers = (try? BookSourceHeaderResolver().resolve(source)) ?? [:]
        for key in headers.keys where ["content-type", "content-length", "accept-encoding", "host"].contains(key.lowercased()) {
            headers.removeValue(forKey: key)
        }
        guard var stream = OnlineAudioStream.parse(report.content, defaultHeaders: headers) else {
            let reason = report.diagnostics.first(where: { $0.severity == .error })?.message
            throw OnlineAudioError(message: reason.map { "没有取到音频地址：\($0)" } ?? "书源没有给出这一章的音频地址")
        }
        if source.enabledCookieJar == true,
           !stream.headers.keys.contains(where: { $0.caseInsensitiveCompare("Cookie") == .orderedSame }) {
            let cookie = LegadoCookieStore.shared.cookieHeader(for: stream.url.absoluteString)
            if !cookie.isEmpty { stream.headers["Cookie"] = cookie }
        }
        return stream
    }

    /// 锁屏 / 控制中心的封面：在线书用书源给的封面（带书源请求头）。
    private func loadOnlineArtwork(book: Book, source: BookSource) {
        let address = (book.customCoverUrl?.isEmpty == false ? book.customCoverUrl : book.coverUrl) ?? ""
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        let generation = openGeneration
        Task { @MainActor in
            var request = URLRequest(url: url, timeoutInterval: 20)
            for (key, value) in (try? BookSourceHeaderResolver().resolve(source)) ?? [:] {
                request.setValue(value, forHTTPHeaderField: key)
            }
            guard let response = try? await URLSessionHTTPTransport.shared.data(for: request),
                  let image = UIImage(data: response.data) else { return }
            guard self.openGeneration == generation, !self.isClosed else { return }
            self.artwork = image
            self.nowPlayingArtwork = Self.makeArtwork(image)
            self.updateNowPlaying()
        }
    }

    /// 压缩包里的音频解压到这里，只留正在听的这一章和下一章。
    private var cacheDirectory: URL? {
        guard let book else { return nil }
        return Self.cacheDirectory(forBookURL: book.bookUrl)
    }

    /// 按书库里的文件名分文件夹（应用更新后沙盒路径会变，文件名不变）。删书、改名时书库那边会清掉（LocalBookArtifacts）。
    nonisolated static func cacheDirectory(forBookURL bookURL: String) -> URL {
        LocalAudiobook.playbackCacheDirectory(forBookURL: bookURL)
    }

    var currentTitle: String {
        chapters.indices.contains(currentIndex) ? chapters[currentIndex].title : (book?.name ?? "")
    }

    /// 这本书正在播放器里（播放页再出现时接上，不重新打开）。
    func isActive(for book: Book) -> Bool {
        !isClosed && self.book?.bookUrl == book.bookUrl
    }

    var canGoPrevious: Bool { currentIndex > 0 || elapsed > 3 }
    var canGoNext: Bool { currentIndex + 1 < chapters.count }

    // MARK: 打开

    func open(book: Book, fileURL: URL, chapter: Int, positionMs: Int) {
        // 还在放别的书：先停下并保存那本书的进度。
        if !isClosed, self.book?.bookUrl != book.bookUrl { close() }
        // 换了一本书：不再显示上一本的封面、目录（新书没有封面时封面会一直是上一本的）。
        if self.book?.bookUrl != book.bookUrl {
            artwork = nil
            nowPlayingArtwork = nil
            chapters = []
            currentIndex = 0
            elapsed = 0
            duration = 0
        }
        // 播放页消失后又出现（SwiftUI 有时会这样）：重新打开，不再是一个按了没反应的空播放器。
        isClosed = false
        let credits = LocalAudiobook.credits(forBookURL: book.bookUrl)
        openingCredits = credits.opening
        closingCredits = credits.closing
        closingHandledIndex = nil
        openGeneration &+= 1
        let generation = openGeneration
        self.book = book
        self.fileURL = fileURL
        online = nil
        streamCache = [:]
        for task in streamTasks.values { task.cancel() }
        streamTasks = [:]
        loadedFileURL = nil
        isArchive = fileURL.pathExtension.lowercased() == LocalAudiobook.archiveExtension
        isLoading = true
        errorMessage = nil
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<LocalAudiobookInfo, Error> in
                Result { try LocalAudiobook.inspect(url: fileURL, fallbackTitle: book.name) }
            }.value
            guard !self.isClosed, self.openGeneration == generation else { return }
            switch result {
            case .failure(let error):
                self.isLoading = false
                self.errorMessage = FileManager.default.fileExists(atPath: fileURL.path)
                    ? error.localizedDescription : "本地书文件已丢失"
            case .success(let info):
                self.chapters = info.chapters
                if let data = info.coverData, let image = UIImage(data: data) {
                    self.artwork = image
                    self.nowPlayingArtwork = Self.makeArtwork(image)
                } else {
                    self.artwork = nil
                    self.nowPlayingArtwork = nil
                }
                // 应用里的朗读在读别的书：先停掉它（两个声音不能同时放）。
                if ReaderSpeechController.shared.isActive { ReaderSpeechController.shared.stop() }
                self.activateAudioSession()
                self.installObservers()
                self.installRemoteCommands()
                let index = min(max(chapter, 0), max(info.chapters.count - 1, 0))
                self.load(chapter: index, at: Double(max(positionMs, 0)) / 1_000, play: true)
            }
        }
    }

    /// 停止播放、保存进度、放开锁屏控制（关掉播放页时）。
    func close() {
        guard !isClosed else { return }
        saveProgress(force: true)
        isClosed = true
        intendsToPlay = false
        sleepTask?.cancel()
        sleepMinutesRemaining = 0
        stopsAtChapterEnd = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        statusObservation = nil
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
        if let routeChangeObserver { NotificationCenter.default.removeObserver(routeChangeObserver) }
        routeChangeObserver = nil
        loadedFileURL = nil
        online = nil
        streamCache = [:]
        for task in streamTasks.values { task.cancel() }
        streamTasks = [:]
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets = []
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        book = nil
        reopenRequest = nil
    }

    /// 马上保存进度（收起播放页时）。
    func saveNow() {
        saveProgress(force: true)
    }

    /// 应用里的朗读要开始了：先暂停有声书（两个声音不能同时放）。
    func pauseForOtherAudio() {
        guard !isClosed, isPlaying else { return }
        intendsToPlay = false
        player.pause()
        saveProgress(force: true)
    }

    // MARK: 播放

    func togglePlay() {
        if isPlaying {
            intendsToPlay = false
            player.pause()
            saveProgress(force: true)
        } else {
            guard !isClosed, chapters.indices.contains(currentIndex) else { return }
            if online != nil, errorMessage != nil || loadedFileURL == nil {
                // 在线有声书这一章没取到 / 放不了：重新取地址再放。
                load(chapter: currentIndex, at: elapsed, play: true)
                return
            }
            // 整本听完了（进度停在最后一章末尾）：从这一章开头重新放，不再按了播放没反应。
            if duration > 0, elapsed >= duration - 1, !canGoNext {
                seek(toChapterTime: 0)
            }
            // 应用里的朗读还开着：先停掉（两个声音不能同时放）。
            if ReaderSpeechController.shared.isActive { ReaderSpeechController.shared.stop() }
            intendsToPlay = true
            activateAudioSession()
            player.playImmediately(atRate: rate)
        }
    }

    func skip(by seconds: Double) {
        seek(toChapterTime: elapsed + seconds)
    }

    /// 拖动进度：这一章里的第几秒。
    func seek(toChapterTime time: Double) {
        guard chapters.indices.contains(currentIndex) else { return }
        let length = duration > 0 ? duration : .greatestFiniteMagnitude
        let target = min(max(0, time), max(0, length - 0.5))
        elapsed = target
        let absolute = (chapters[currentIndex].start ?? 0) + target
        beginSeek(to: absolute)
        updateNowPlaying()
        saveProgress(force: true)
    }

    func next() {
        guard canGoNext else { return }
        load(chapter: currentIndex + 1, at: 0, play: true, skipsOpening: true)
    }

    /// 上一章：这一章已经听了几秒时先回到开头。
    func previous() {
        if elapsed > 3 || currentIndex == 0 {
            seek(toChapterTime: 0)
        } else {
            load(chapter: currentIndex - 1, at: 0, play: true, skipsOpening: true)
        }
    }

    func select(chapter index: Int) {
        guard chapters.indices.contains(index) else { return }
        load(chapter: index, at: 0, play: true, skipsOpening: true)
    }

    /// 从书签跳过去：第几章、章内第几毫秒（准确位置，不跳片头）。
    func jump(toChapter index: Int, positionMs: Int) {
        let target = LocalAudiobook.bookmarkTarget(chapterIndex: index, positionMs: positionMs, chapterCount: chapters.count)
        guard chapters.indices.contains(target.chapter) else { return }
        load(chapter: target.chapter, at: Double(target.positionMs) / 1_000, play: true)
    }

    /// 标记为已听完：停在最后一章末尾（书架算作已读完），再按播放从最后一章开头放。
    func markFinished() {
        guard !chapters.isEmpty, !isClosed else { return }
        intendsToPlay = false
        player.pause()
        let last = chapters.count - 1
        let length = chapters[last].duration ?? 0
        load(chapter: last, at: max(length - 1, 0.001), play: false)
    }

    /// 这本书跳过片头、片尾几秒（0 表示不跳）。
    func setCredits(opening: Int, closing: Int) {
        guard let book else { return }
        openingCredits = LocalAudiobook.clampedCredits(opening)
        closingCredits = LocalAudiobook.clampedCredits(closing)
        closingHandledIndex = nil
        LocalAudiobook.setCredits(opening: openingCredits, closing: closingCredits, forBookURL: book.bookUrl)
    }

    // MARK: 定时关闭

    func startSleepTimer(minutes: Int) {
        sleepTask?.cancel()
        stopsAtChapterEnd = false
        sleepMinutesRemaining = max(minutes, 0)
        guard minutes > 0 else { return }
        sleepTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled, let self else { return }
                // 暂停时不计时。
                guard self.isPlaying else { continue }
                self.sleepMinutesRemaining -= 1
                if self.sleepMinutesRemaining <= 0 {
                    self.sleepMinutesRemaining = 0
                    self.intendsToPlay = false
                    self.player.pause()
                    self.saveProgress(force: true)
                    return
                }
            }
        }
    }

    func stopAtChapterEnd() {
        sleepTask?.cancel()
        sleepMinutesRemaining = 0
        stopsAtChapterEnd = true
    }

    func cancelSleepTimer() {
        sleepTask?.cancel()
        sleepMinutesRemaining = 0
        stopsAtChapterEnd = false
    }

    // MARK: 载入一章

    /// `skipsOpening`：换章（下一章、上一章、目录、一章放完接着放）时从片头之后开始。
    private func load(chapter index: Int, at seconds: Double, play: Bool, skipsOpening: Bool = false) {
        guard chapters.indices.contains(index), fileURL != nil || online != nil else { return }
        let archive = fileURL
        loadGeneration &+= 1
        let generation = loadGeneration
        let chapter = chapters[index]
        currentIndex = index
        closingHandledIndex = nil
        var start = max(0, seconds)
        if skipsOpening, start == 0 {
            start = LocalAudiobook.openingSkip(opening: openingCredits, closing: closingCredits, duration: chapter.duration ?? 0)
        }
        elapsed = start
        duration = chapter.duration ?? 0
        isLoading = true
        errorMessage = nil
        Task { @MainActor in
            let url: URL
            var headers: [String: String] = [:]
            do {
                if self.online != nil {
                    // 在线有声书：按书源规则取这一章的音频地址（先停下上一章，免得换章时还在放旧的）。
                    if self.loadedFileURL != nil, self.streamCache[index] == nil { self.player.pause() }
                    let stream = try await self.onlineStream(for: index)
                    url = stream.url
                    headers = stream.headers
                } else if let archive {
                    url = try await self.playableURL(for: index, chapter: chapter, archive: archive)
                } else {
                    return
                }
            } catch {
                guard self.loadGeneration == generation, !self.isClosed else { return }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
                return
            }
            guard self.loadGeneration == generation, !self.isClosed else { return }
            if self.loadedFileURL != url {
                let item = url.isFileURL || headers.isEmpty
                    ? AVPlayerItem(url: url)
                    : AVPlayerItem(asset: HeaderedMediaAsset.make(url: url, headers: headers))
                if let endObserver = self.endObserver { NotificationCenter.default.removeObserver(endObserver) }
                self.endObserver = Self.observeEnd(of: item, owner: self)
                self.statusObservation = Self.observeStatus(of: item, owner: self)
                self.player.replaceCurrentItem(with: item)
                self.loadedFileURL = url
            }
            self.beginSeek(to: (chapter.start ?? 0) + self.elapsed)
            self.isLoading = false
            if play {
                self.intendsToPlay = true
                self.activateAudioSession()
                self.player.playImmediately(atRate: self.rate)
            }
            self.updateNowPlaying()
            self.saveProgress(force: true)
            self.prepareNext(after: index)
        }
    }

    /// 这一章能直接播放的文件：单个文件就是它本身；压缩包里的音频解压到缓存（已经解压过就直接用）。
    private func playableURL(for index: Int, chapter: LocalAudiobookChapter, archive: URL) async throws -> URL {
        guard let entryPath = chapter.entryPath, isArchive, let directory = cacheDirectory else { return archive }
        let target = Self.cachedURL(index: index, entryPath: entryPath, in: directory)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        // 只留正在听的这一章：别的章删掉，不占地方。在这里马上删（几个文件），不放进后台任务：
        // 后台任务晚执行时按的是旧的「要留哪几章」，会把这时正在放的那一章删掉。
        Self.pruneCache(in: directory, keeping: [target.lastPathComponent])
        try await Task.detached(priority: .userInitiated) {
            try LocalAudiobook.extractEntry(entryPath, from: archive, to: target)
        }.value
        return target
    }

    /// 提前解压下一章，换章时不用等。
    private func prepareNext(after index: Int) {
        if online != nil {
            // 在线有声书：提前把下一章的音频地址解析好，换章时不用再等书源。
            guard chapters.indices.contains(index + 1), streamCache[index + 1] == nil else { return }
            Task { @MainActor in _ = try? await self.onlineStream(for: index + 1) }
            return
        }
        guard isArchive, let fileURL, let directory = cacheDirectory, chapters.indices.contains(index + 1),
              let currentPath = chapters[index].entryPath, let nextPath = chapters[index + 1].entryPath else { return }
        let current = Self.cachedURL(index: index, entryPath: currentPath, in: directory)
        let next = Self.cachedURL(index: index + 1, entryPath: nextPath, in: directory)
        // 正在听的这一章和下一章以外的删掉（同上，马上删）。
        Self.pruneCache(in: directory, keeping: [current.lastPathComponent, next.lastPathComponent])
        guard !FileManager.default.fileExists(atPath: next.path) else { return }
        Task.detached(priority: .utility) {
            // 换章时可能同时在解同一个文件：各自写自己的临时文件，先解完的那份算数（见 extractEntry）。
            try? LocalAudiobook.extractEntry(nextPath, from: fileURL, to: next)
        }
    }

    nonisolated private static func cachedURL(index: Int, entryPath: String, in directory: URL) -> URL {
        LocalAudiobook.cachedTrackURL(index: index, entryPath: entryPath, in: directory)
    }

    /// 删掉别的章（正在解压的、要留的那几章的临时文件不删）。
    nonisolated private static func pruneCache(in directory: URL, keeping names: Set<String>) {
        LocalAudiobook.pruneCache(in: directory, keeping: names)
    }

    /// 删书时清掉这本书解压出来的音频。
    nonisolated static func removeCache(forBookURL bookURL: String) {
        LocalAudiobook.removePlaybackCache(forBookURL: bookURL)
    }

    // MARK: 进度

    /// 跳转还没完成：这期间播放器报的时间还是旧的，不拿来换章、存进度。
    private var seekGeneration = 0
    private var isSeeking = false

    private func beginSeek(to seconds: Double) {
        seekGeneration &+= 1
        isSeeking = true
        Self.seek(player, to: seconds, owner: self, generation: seekGeneration)
    }

    fileprivate func seekFinished(_ generation: Int) {
        if generation == seekGeneration { isSeeking = false }
    }

    private func tick(_ time: CMTime) {
        guard !isClosed, !isLoading, !isSeeking, chapters.indices.contains(currentIndex) else { return }
        let absolute = time.seconds
        guard absolute.isFinite else { return }
        if !isArchive, online == nil, chapters.count > 1 {
            // 单个文件里按章节标记换章。
            let index = LocalAudiobook.chapterIndex(forTime: absolute, chapters: chapters)
            if index != currentIndex {
                let finished = currentIndex
                currentIndex = index
                duration = chapters[index].duration ?? 0
                closingHandledIndex = nil
                if stopsAtChapterEnd, index > finished {
                    stopsAtChapterEnd = false
                    intendsToPlay = false
                    player.pause()
                    seek(toChapterTime: 0)
                } else if index == finished + 1, isPlaying {
                    // 放到了下一章：按播放模式换章（单章循环、随机），否则跳过片头。
                    let target = LocalAudiobook.chapterAfterFinishing(finished, count: chapters.count, mode: playMode) ?? index
                    if target != index {
                        load(chapter: target, at: 0, play: true, skipsOpening: true)
                        return
                    }
                    let skip = LocalAudiobook.openingSkip(opening: openingCredits, closing: closingCredits,
                                                          duration: chapters[index].duration ?? 0)
                    if skip > 0 {
                        seek(toChapterTime: skip)
                        return
                    }
                }
                saveProgress(force: true)
            }
        }
        let start = chapters[currentIndex].start ?? 0
        elapsed = max(0, absolute - start)
        if duration <= 0, let itemDuration = player.currentItem?.duration.seconds, itemDuration.isFinite, itemDuration > 0 {
            duration = max(0, itemDuration - start)
        }
        // 放到片尾：跳过，当这一章已经放完。
        if isPlaying, closingCredits > 0, closingHandledIndex != currentIndex,
           LocalAudiobook.reachedClosingCredits(elapsed: elapsed, duration: duration,
                                                opening: openingCredits, closing: closingCredits) {
            closingHandledIndex = currentIndex
            finishChapter(currentIndex)
            return
        }
        if isPlaying { saveProgress(force: false) }
        updateNowPlaying()
    }

    private func itemDidEnd() {
        guard !isClosed else { return }
        // 压缩包：这一章的音频放完了。单个文件：整个文件放完了，也就是最后一章放完了。
        finishChapter(currentIndex)
    }

    /// 第 `finished` 章放完：按播放模式接着放下一章（或同一章、随机一章），没有了就停在最后。
    private func finishChapter(_ finished: Int) {
        let target = LocalAudiobook.chapterAfterFinishing(finished, count: chapters.count, mode: playMode)
        if stopsAtChapterEnd {
            // 定时「本章结束」：停下，下次按播放从接下来那一章开始。
            stopsAtChapterEnd = false
            intendsToPlay = false
            if let target {
                player.pause()
                load(chapter: target, at: 0, play: false, skipsOpening: true)
                return
            }
        } else if let target {
            load(chapter: target, at: 0, play: true, skipsOpening: true)
            return
        }
        // 听完了：进度停在最后（再按播放从这一章开头放）。
        intendsToPlay = false
        player.pause()
        if duration > 0 { elapsed = duration }
        saveProgress(force: true)
        updateNowPlaying()
    }

    private func saveProgress(force: Bool) {
        guard chapters.indices.contains(currentIndex), !isClosed else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastSavedAt) >= 5 else { return }
        lastSavedAt = now
        guard let book else { return }
        let index = onlineChapter(atPlayerIndex: currentIndex)?.index ?? currentIndex
        onSaveProgress?(book, index, chapters[currentIndex].title, Int((elapsed * 1_000).rounded()))
    }

    // MARK: 系统

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        if (try? session.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio, options: [])) == nil {
            try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        }
        try? session.setActive(true)
    }

    private func installObservers() {
        if timeObserver == nil { timeObserver = Self.observeTime(of: player, owner: self) }
        if interruptionObserver == nil { interruptionObserver = Self.observeInterruptions(owner: self) }
        if routeChangeObserver == nil { routeChangeObserver = Self.observeRouteChanges(owner: self) }
    }

    /// 电话、Siri、闹钟打断：系统已经让播放器停下；打断结束、系统说可以接着放时，用户原本在听就接着放。
    fileprivate func audioInterruption(began: Bool, shouldResume: Bool) {
        guard !isClosed else { return }
        if began {
            saveProgress(force: true)
        } else if shouldResume, intendsToPlay, !isPlaying {
            activateAudioSession()
            player.playImmediately(atRate: rate)
        }
    }

    /// 拔掉耳机、断开蓝牙：系统停下播放，之后的打断结束也不再自动接着放（不从扬声器突然放出来）。
    fileprivate func audioRouteLost() {
        intendsToPlay = false
    }

    fileprivate func playbackStateChanged(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
        updateNowPlaying()
        if !playing { saveProgress(force: true) }
    }

    fileprivate func itemFailed(_ message: String) {
        isLoading = false
        errorMessage = "播放失败：\(message)"
        if online != nil {
            // 在线音频地址可能过期了：下次播放这一章时重新向书源要地址。
            streamCache[currentIndex] = nil
            loadedFileURL = nil
        }
    }

    private func updateNowPlaying() {
        guard !isClosed, let book else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentTitle,
            MPMediaItemPropertyAlbumTitle: book.name,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
        if !book.author.isEmpty { info[MPMediaItemPropertyArtist] = book.author }
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if chapters.count > 1 {
            info[MPNowPlayingInfoPropertyChapterNumber] = currentIndex
            info[MPNowPlayingInfoPropertyChapterCount] = chapters.count
        }
        if let nowPlayingArtwork { info[MPMediaItemPropertyArtwork] = nowPlayingArtwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func installRemoteCommands() {
        guard remoteTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.isEnabled = true
        center.skipBackwardCommand.isEnabled = true
        addRemote(center.playCommand) { player, _ in
            if !player.isPlaying { player.togglePlay() }
        }
        addRemote(center.pauseCommand) { player, _ in
            if player.isPlaying { player.togglePlay() }
        }
        addRemote(center.togglePlayPauseCommand) { player, _ in player.togglePlay() }
        addRemote(center.nextTrackCommand) { player, _ in player.next() }
        addRemote(center.previousTrackCommand) { player, _ in player.previous() }
        addRemote(center.skipForwardCommand) { player, _ in player.skip(by: 15) }
        addRemote(center.skipBackwardCommand) { player, _ in player.skip(by: -15) }
        addRemote(center.changePlaybackPositionCommand) { player, position in player.seek(toChapterTime: position) }
    }

    private func addRemote(_ command: MPRemoteCommand, action: @escaping @MainActor @Sendable (LocalAudiobookPlayer, Double) -> Void) {
        command.isEnabled = true
        remoteTargets.append((command, Self.addRemoteTarget(command, owner: self, action: action)))
    }

    // MARK: 回调（在系统的线程里调用：都在非隔离的静态方法里创建，闭包不继承主线程隔离）

    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    nonisolated private static func addRemoteTarget(_ command: MPRemoteCommand, owner: LocalAudiobookPlayer,
                                                    action: @escaping @MainActor @Sendable (LocalAudiobookPlayer, Double) -> Void) -> Any {
        command.addTarget { @Sendable [weak owner] event in
            guard let owner else { return .noSuchContent }
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime ?? 0
            if Thread.isMainThread {
                MainActor.assumeIsolated { action(owner, position) }
            } else {
                DispatchQueue.main.sync { MainActor.assumeIsolated { action(owner, position) } }
            }
            return .success
        }
    }

    nonisolated private static func seek(_ player: AVPlayer, to seconds: Double, owner: LocalAudiobookPlayer, generation: Int) {
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600), toleranceBefore: .zero,
                    toleranceAfter: .zero) { [weak owner] _ in
            Task { @MainActor in owner?.seekFinished(generation) }
        }
    }

    nonisolated private static func observeTime(of player: AVPlayer, owner: LocalAudiobookPlayer) -> Any {
        player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak owner] time in
            MainActor.assumeIsolated { owner?.tick(time) }
        }
    }

    nonisolated private static func observeEnd(of item: AVPlayerItem, owner: LocalAudiobookPlayer) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak owner] _ in
            Task { @MainActor in owner?.itemDidEnd() }
        }
    }

    nonisolated private static func observeStatus(of item: AVPlayerItem, owner: LocalAudiobookPlayer) -> NSKeyValueObservation {
        item.observe(\.status, options: [.new]) { [weak owner] item, _ in
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription ?? "无法播放这个音频"
            Task { @MainActor in owner?.itemFailed(message) }
        }
    }

    nonisolated private static func observeInterruptions(owner: LocalAudiobookPlayer) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: AVAudioSession.sharedInstance(), queue: .main) { [weak owner] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            guard let type, let kind = AVAudioSession.InterruptionType(rawValue: type) else { return }
            let began = kind == .began
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            Task { @MainActor in owner?.audioInterruption(began: began, shouldResume: shouldResume) }
        }
    }

    nonisolated private static func observeRouteChanges(owner: LocalAudiobookPlayer) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                               object: AVAudioSession.sharedInstance(), queue: .main) { [weak owner] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            Task { @MainActor in owner?.audioRouteLost() }
        }
    }

    /// 播放 / 暂停状态（timeControlStatus 在系统线程里变化）。
    nonisolated fileprivate static func observePlayback(of player: AVPlayer, owner: LocalAudiobookPlayer) -> NSKeyValueObservation {
        player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak owner] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor in owner?.playbackStateChanged(playing) }
        }
    }

    private var playbackObservation: NSKeyValueObservation?

    init() {
        playbackObservation = Self.observePlayback(of: player, owner: self)
    }
}

/// 在线有声书取不到音频地址时的提示。
struct OnlineAudioError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

/// 带请求头的音频资源（移植自 Yuedu-reader 的 HeaderedMediaAsset，MPL-2.0，见 THIRD_PARTY_NOTICES.md）。
/// 不少有声书的音频地址要校验书源的 User-Agent / Referer / Cookie（安卓阅读同样把请求头交给播放器）。
/// `AVURLAssetHTTPHeaderFieldsKey` 不是公开常量，但这是不经过资源加载代理就能带请求头的唯一办法，
/// 各个 iOS 版本都认；只在这里用，将来不认了只改这一处。
enum HeaderedMediaAsset {
    static func make(url: URL, headers: [String: String]) -> AVURLAsset {
        let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        return AVURLAsset(url: url, options: options)
    }
}

// MARK: - 播放页

/// 迷你播放条上轻点重新打开播放页。
struct LocalAudiobookReopenRequest: Identifiable {
    let id = UUID()
    let book: Book
}

/// 快进按钮（Yuedu「快转按钮」）：快进 15 秒、快进 30 秒，或换成下一章。
enum LocalAudiobookForwardButton: String, CaseIterable {
    case skip15
    case skip30
    case nextChapter

    static let storageKey = "localAudiobookForwardButton"

    var title: String {
        switch self {
        case .skip15: "快进 15 秒"
        case .skip30: "快进 30 秒"
        case .nextChapter: "下一章"
        }
    }

    var systemImage: String {
        switch self {
        case .skip15: "goforward.15"
        case .skip30: "goforward.30"
        case .nextChapter: "forward.end.fill"
        }
    }
}

struct LocalAudiobookPlayerView: View {
    let book: Book
    /// 从目录或书签点进来时从这一章听；nil 时从书架记录的进度接着听（正在放这本书时接上）。
    var initialChapter: Int? = nil
    /// 从书签点进来：章内第几毫秒（准确位置）；从目录进来时为 nil（从章首、跳过片头）。
    var initialPositionMs: Int? = nil
    /// 音频书源的书：目录（含卷名，`initialChapter` 是这里的序号）和书源。本地有声书为 nil。
    var onlineChapters: [BookChapter]? = nil
    var source: BookSource? = nil

    private var isOnlineBook: Bool { source != nil || player.isOnline && player.isActive(for: book) }

    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var player = LocalAudiobookPlayer.shared
    @AppStorage(LocalAudiobookForwardButton.storageKey) private var forwardButtonRaw = LocalAudiobookForwardButton.skip15.rawValue
    @State private var showsChapters = false
    @State private var showsBookmarks = false
    @State private var showsCredits = false
    @State private var showsCustomRate = false
    @State private var showsCustomSleep = false
    @State private var showsGroup = false
    @State private var showsDetail = false
    @State private var confirmsRemoval = false
    @State private var scrubbing: Double?
    @State private var notice: String?
    @State private var noticeGeneration = 0
    @State private var exporter = BookFileExporter()

    private var storedBook: Book {
        library.books.first { $0.bookUrl == book.bookUrl } ?? book
    }

    private var forwardButton: LocalAudiobookForwardButton {
        LocalAudiobookForwardButton(rawValue: forwardButtonRaw) ?? .skip15
    }

    var body: some View {
        mainColumn
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .overlay(alignment: .top) { noticeView }
        .navigationBarHidden(true)
        .onAppear(perform: start)
        .onDisappear(perform: collapse)
        .sheet(isPresented: $showsChapters) {
            LocalAudiobookChapterList(player: player) { showsChapters = false }
        }
        .background { toolSheets }
        .confirmationDialog("从书架移除《\(book.name)》？", isPresented: $confirmsRemoval, titleVisibility: .visible) {
            Button("移出书架", role: .destructive) { removeFromShelf() }
            Button("取消", role: .cancel) {}
        }
    }

    private var mainColumn: some View {
        VStack(spacing: 0) {
            header
            Spacer(minLength: 12)
            artworkView
            Spacer(minLength: 16)
            titles
            progressSection
                .padding(.top, 18)
            controls
                .padding(.top, 10)
            toolRow
                .padding(.top, 18)
            LocalAudiobookVolumeRow()
                .frame(height: 34)
                .padding(.top, 14)
            Spacer(minLength: 12)
        }
    }

    /// 书签、片头片尾、倍速、定时、分组、详情的弹出页。每个挂在自己的空视图上（iOS 15 一个视图上只能弹出最后一个 sheet）。
    @ViewBuilder private var toolSheets: some View {
        Color.clear
            .sheet(isPresented: $showsBookmarks) {
                LocalAudiobookBookmarkList(book: storedBook) { chapter, milliseconds in
                    showsBookmarks = false
                    player.jump(toChapter: chapter, positionMs: milliseconds)
                } onClose: { showsBookmarks = false }
                .environmentObject(activity)
            }
        Color.clear
            .sheet(isPresented: $showsCredits) {
                LocalAudiobookCreditsSheet(opening: player.openingCredits, closing: player.closingCredits) { opening, closing in
                    player.setCredits(opening: opening, closing: closing)
                    showsCredits = false
                } onClose: { showsCredits = false }
            }
        Color.clear
            .sheet(isPresented: $showsCustomRate) {
                LocalAudiobookRateSheet(rate: player.rate) { rate in
                    player.rate = rate
                    showsCustomRate = false
                } onClose: { showsCustomRate = false }
            }
        Color.clear
            .sheet(isPresented: $showsCustomSleep) {
                LocalAudiobookSleepSheet { minutes in
                    player.startSleepTimer(minutes: minutes)
                    showsCustomSleep = false
                } onClose: { showsCustomSleep = false }
            }
        Color.clear
            .sheet(isPresented: $showsGroup) {
                BookshelfBookFolderSheet(book: storedBook, groupID: BookGroup.idAll) { text in
                    showNotice(text)
                }
                .environmentObject(library)
            }
        Color.clear
            .sheet(isPresented: $showsDetail) {
                ReadingNavigationStack {
                    LocalBookDetailView(book: storedBook)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("关闭") { showsDetail = false } }
                        }
                }
                .environmentObject(library)
                .environmentObject(activity)
            }
    }

    private func start() {
        LegadoCrashLog.mark("有声书打开《\(book.name)》")
        ReaderOpenSignal.ready = true
        activity.beginReading(book)
        player.visiblePages += 1
        ReaderAutoResume.readerOpened(book)
        installSaveHandler()
        if player.isActive(for: book) {
            // 收起后又打开（迷你播放条、书架）：接着放，不重新打开；从目录、书签进来时跳过去。
            if let initialChapter {
                // 在线有声书：目录序号换算成播放器里的章（去掉了卷名）；正在放的就是这一章时不打断。
                let target = player.isOnline ? player.playerIndex(forBookChapter: initialChapter) : initialChapter
                if let initialPositionMs {
                    player.jump(toChapter: target, positionMs: initialPositionMs)
                } else if !(player.isOnline && target == player.currentIndex) {
                    player.select(chapter: target)
                }
            }
            return
        }
        if let source, let onlineChapters {
            // 音频书源的书：按书源规则逐章取音频地址播放。
            let current = storedBook
            let chapter = initialChapter ?? current.durChapterIndex
            let resumes = initialChapter == nil || initialChapter == current.durChapterIndex
            let position = initialPositionMs ?? (resumes ? current.durChapterPos : 0)
            player.openOnline(book: current, source: source, chapters: onlineChapters, chapter: chapter, positionMs: position)
            return
        }
        guard let fileURL = LocalAudiobook.fileURL(of: book) else { return }
        let current = storedBook
        let chapter = initialChapter ?? current.durChapterIndex
        let position = initialChapter == nil ? current.durChapterPos : (initialPositionMs ?? 0)
        player.open(book: current, fileURL: fileURL, chapter: chapter, positionMs: position)
    }

    /// 收起播放页：接着在后台放（迷你播放条），只保存进度。
    private func collapse() {
        player.visiblePages = max(0, player.visiblePages - 1)
        player.saveNow()
        activity.cancelReading(book)
        ReaderAutoResume.readerClosed(book)
    }

    private func installSaveHandler() {
        let library = self.library
        let activity = self.activity
        let player = self.player
        player.onSaveProgress = { target, index, title, milliseconds in
            // 在线有声书记目录里真实的章节（地址、序号），本地有声书照旧。
            let onlineChapter = player.isOnline ? player.onlineChapter(atPlayerIndex: player.playerIndex(forBookChapter: index)) : nil
            let chapter = onlineChapter.map { BookChapter(url: $0.url, title: $0.title, bookUrl: target.bookUrl, index: $0.index) }
                ?? BookChapter(url: "audio:\(index)", title: title, bookUrl: target.bookUrl, index: index)
            Task {
                await library.updateProgress(for: target, chapter: chapter, position: milliseconds)
                // 关掉播放页后晚到的保存不能又开出一段计时（checkpointIfReading 只在播放页开着时记）。
                if UserDefaults.standard.object(forKey: "enableReadRecord") as? Bool ?? true {
                    await activity.checkpointIfReading(target)
                }
            }
        }
    }

    private var header: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起播放页")
            Spacer()
            Text("有声书")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.secondary)
            Spacer()
            moreMenu
        }
        .foregroundColor(.primary)
    }

    /// 更多（Yuedu 的 •••）：书签、播放模式、快进按钮、跳过片头片尾、标记已听完、加入分组、作品详情、分享、移出书架。
    private var moreMenu: some View {
        Menu {
            Section {
                Button { addBookmark() } label: { Label("添加书签", systemImage: "bookmark") }
                Button { showsBookmarks = true } label: { Label("书签列表", systemImage: "list.bullet.rectangle") }
            }
            Section {
                Menu {
                    ForEach(LocalAudiobookPlayMode.allCases, id: \.rawValue) { mode in
                        Button { player.playMode = mode } label: {
                            Label(mode.title, systemImage: player.playMode == mode ? "checkmark" : mode.systemImage)
                        }
                    }
                } label: { Label("播放模式：\(player.playMode.title)", systemImage: player.playMode.systemImage) }
                Menu {
                    ForEach(LocalAudiobookForwardButton.allCases, id: \.rawValue) { option in
                        Button { forwardButtonRaw = option.rawValue } label: {
                            Label(option.title, systemImage: option == forwardButton ? "checkmark" : option.systemImage)
                        }
                    }
                } label: { Label("快进按钮", systemImage: forwardButton.systemImage) }
                Button { showsCredits = true } label: {
                    Label(creditsTitle, systemImage: "forward")
                }
            }
            Section {
                Button { markFinished() } label: { Label("标记为已听完", systemImage: "checkmark.circle") }
                Button { showsGroup = true } label: { Label("加入分组", systemImage: "folder.badge.plus") }
                if !isOnlineBook {
                    Button { showsDetail = true } label: { Label("作品详情", systemImage: "info.circle") }
                    Button { shareOriginalFile() } label: { Label("分享原文件", systemImage: "square.and.arrow.up") }
                }
            }
            if !isOnlineBook || library.books.contains(where: { $0.bookUrl == book.bookUrl }) {
                Section {
                    Button(role: .destructive) { confirmsRemoval = true } label: { Label("移出书架", systemImage: "trash") }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多")
    }

    private var creditsTitle: String {
        if player.openingCredits == 0, player.closingCredits == 0 { return "跳过片头片尾" }
        return "跳过片头 \(player.openingCredits) 秒 · 片尾 \(player.closingCredits) 秒"
    }

    private var artworkView: some View {
        Group {
            if let image = player.artwork {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                BookCoverArtwork(title: book.name, author: book.author, remoteURL: storedBook.displayCoverUrl, width: 220, height: 220)
            }
        }
        .frame(maxWidth: 280, maxHeight: 280)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Color.black.opacity(0.18), radius: 16, y: 6)
        .accessibilityHidden(true)
    }

    private var titles: some View {
        VStack(spacing: 6) {
            Text(player.currentTitle.isEmpty ? book.name : player.currentTitle)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text(book.author.isEmpty ? book.name : "\(book.name) · \(book.author)")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .lineLimit(1)
            if player.chapters.count > 1 {
                Text("第 \(player.currentIndex + 1) / \(player.chapters.count) 章")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            if let message = player.errorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var progressSection: some View {
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { scrubbing ?? player.elapsed },
                    set: { scrubbing = $0 }
                ),
                in: 0...max(player.duration, 1),
                onEditingChanged: { editing in
                    if !editing, let value = scrubbing {
                        player.seek(toChapterTime: value)
                        scrubbing = nil
                    }
                }
            )
            .tint(ReadingTheme.accent)
            .disabled(player.duration <= 0 || player.isLoading)
            .accessibilityLabel("播放进度")
            .accessibilityValue("\(LocalAudiobook.formatTime(player.elapsed)) / \(LocalAudiobook.formatTime(player.duration))")
            HStack {
                Text(LocalAudiobook.formatTime(scrubbing ?? player.elapsed))
                Spacer()
                Text(remainingText)
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.secondary)
            .accessibilityHidden(true)
        }
    }

    private var remainingText: String {
        guard player.duration > 0 else { return "--:--" }
        let position = scrubbing ?? player.elapsed
        return "-" + LocalAudiobook.formatTime(max(0, player.duration - position))
    }

    private var controls: some View {
        HStack(spacing: 0) {
            controlButton("backward.end.fill", label: "上一章", size: 22, enabled: player.canGoPrevious) { player.previous() }
            controlButton("gobackward.15", label: "后退 15 秒", size: 24) { player.skip(by: -15) }
            playButton
            forwardControl
            if forwardButton != .nextChapter {
                controlButton("forward.end.fill", label: "下一章", size: 22, enabled: player.canGoNext) { player.next() }
            }
        }
        .foregroundColor(.primary)
    }

    private var playButton: some View {
        Button { player.togglePlay() } label: {
            ZStack {
                Circle().fill(ReadingTheme.accent)
                if player.isLoading && !player.isPlaying {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundColor(.white)
                        .offset(x: player.isPlaying ? 0 : 2)
                }
            }
            .frame(width: 72, height: 72)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .disabled(player.chapters.isEmpty)
        .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
    }

    @ViewBuilder private var forwardControl: some View {
        switch forwardButton {
        case .skip15:
            controlButton("goforward.15", label: "快进 15 秒", size: 24) { player.skip(by: 15) }
        case .skip30:
            controlButton("goforward.30", label: "快进 30 秒", size: 24) { player.skip(by: 30) }
        case .nextChapter:
            controlButton("forward.end.fill", label: "下一章", size: 22, enabled: player.canGoNext) { player.next() }
        }
    }

    private func controlButton(_ symbol: String, label: String, size: CGFloat, enabled: Bool = true,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .regular))
                .frame(maxWidth: .infinity, minHeight: 56)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || player.chapters.isEmpty)
        .opacity(enabled ? 1 : 0.3)
        .accessibilityLabel(label)
    }

    private var toolRow: some View {
        HStack(spacing: 10) {
            rateMenu
            sleepMenu
            Button { showsBookmarks = true } label: {
                toolLabel("bookmark", "书签")
            }
            .buttonStyle(.plain)
            Button { showsChapters = true } label: {
                toolLabel("list.bullet", "目录")
            }
            .buttonStyle(.plain)
            .disabled(player.chapters.isEmpty)
        }
        .foregroundColor(.primary)
    }

    private var rateMenu: some View {
        Menu {
            ForEach(LocalAudiobookPlayer.rates, id: \.self) { rate in
                Button {
                    player.rate = rate
                } label: {
                    if rate == player.rate {
                        Label(Self.rateText(rate), systemImage: "checkmark")
                    } else {
                        Text(Self.rateText(rate))
                    }
                }
            }
            Button { showsCustomRate = true } label: { Label("自定义…", systemImage: "slider.horizontal.3") }
        } label: {
            toolLabel("speedometer", Self.rateText(player.rate))
        }
        .accessibilityLabel("播放速度")
    }

    private var sleepMenu: some View {
        Menu {
            Button("不定时") { player.cancelSleepTimer() }
            Button("本章结束") { player.stopAtChapterEnd() }
            ForEach([5, 10, 15, 30, 45, 60, 90], id: \.self) { minutes in
                Button(minutes == 60 ? "1 小时" : "\(minutes) 分钟") { player.startSleepTimer(minutes: minutes) }
            }
            Button { showsCustomSleep = true } label: { Label("自定义…", systemImage: "timer") }
        } label: {
            toolLabel(player.sleepMinutesRemaining > 0 || player.stopsAtChapterEnd ? "moon.zzz.fill" : "moon.zzz", sleepText)
        }
        .accessibilityLabel("定时关闭")
    }

    private var sleepText: String {
        if player.stopsAtChapterEnd { return "本章结束" }
        if player.sleepMinutesRemaining > 0 { return "\(player.sleepMinutesRemaining) 分钟" }
        return "定时"
    }

    private func toolLabel(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 40)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
    }

    @ViewBuilder private var noticeView: some View {
        if let notice {
            Text(notice)
                .font(.subheadline)
                .foregroundColor(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Capsule().fill(Color.black.opacity(0.78)))
                .padding(.top, 52)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    private func showNotice(_ text: String) {
        noticeGeneration &+= 1
        let generation = noticeGeneration
        withAnimation(.easeOut(duration: 0.2)) { notice = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard generation == noticeGeneration else { return }
            withAnimation(.easeOut(duration: 0.2)) { notice = nil }
        }
    }

    // MARK: 书签、标记已听完、分享、移出书架

    private func addBookmark() {
        guard player.isActive(for: book), player.chapters.indices.contains(player.currentIndex) else { return }
        let index = player.currentIndex
        let title = player.chapters[index].title
        let milliseconds = Int((player.elapsed * 1_000).rounded())
        let current = storedBook
        let chapter = BookChapter(url: "audio:\(index)", title: title, bookUrl: current.bookUrl, index: index)
        let text = LocalAudiobook.bookmarkText(chapterTitle: title, positionMs: milliseconds)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task {
            await activity.addBookmark(book: current, chapter: chapter, position: milliseconds, content: text)
            showNotice("已添加书签 \(LocalAudiobook.formatTime(Double(milliseconds) / 1_000))")
        }
    }

    private func markFinished() {
        player.markFinished()
        showNotice("已标记为听完")
    }

    private func shareOriginalFile() {
        guard let fileURL = LocalAudiobook.fileURL(of: storedBook) else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            showNotice("本地书文件已丢失")
            return
        }
        let fileExporter = exporter
        let fileExtension = fileURL.pathExtension.lowercased() == LocalAudiobook.archiveExtension ? "zip" : fileURL.pathExtension.lowercased()
        let filename = storedBook.name + "." + fileExtension
        Task {
            do {
                let file = try await fileExporter.originalFile(fileURL, filename: filename)
                SystemPresenter.share([file.url]) {
                    Task { try? await fileExporter.discard(file) }
                }
            } catch {
                showNotice("分享失败：\(error.localizedDescription)")
            }
        }
    }

    private func removeFromShelf() {
        let target = storedBook
        if player.isActive(for: target) { player.close() }
        Task {
            await BookshelfRemoval.remove(target, library: library)
            dismiss()
        }
    }

    static func rateText(_ rate: Float) -> String {
        let value = (Double(rate) * 100).rounded() / 100
        let text = value == value.rounded() ? String(format: "%.1f", value) : String(format: "%g", value)
        return text + "×"
    }
}

/// 系统音量滑杆和 AirPlay 按钮（Yuedu 播放页底部那一行）。
private struct LocalAudiobookVolumeRow: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill")
                .font(.caption)
                .foregroundColor(.secondary)
            LocalAudiobookVolumeSlider()
                .frame(height: 30)
            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
                .foregroundColor(.secondary)
            LocalAudiobookRoutePicker()
                .frame(width: 30, height: 30)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct LocalAudiobookVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.tintColor = UIColor(ReadingTheme.accent)
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

private struct LocalAudiobookRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView(frame: .zero)
        view.activeTintColor = UIColor(ReadingTheme.accent)
        view.tintColor = .secondaryLabel
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// 有声书的书签：按章节和章内时间记，点一下跳到准确位置，左滑删除。
struct LocalAudiobookBookmarkList: View {
    let book: Book
    let onSelect: (Int, Int) -> Void
    let onClose: () -> Void
    @EnvironmentObject private var activity: ReadingActivityModel

    var body: some View {
        ReadingNavigationStack {
            Group {
                let bookmarks = activity.bookmarks(for: book)
                if bookmarks.isEmpty {
                    ReadingUnavailableView(
                        "本书还没有书签",
                        systemImage: "bookmark",
                        description: Text("在播放页右上角「更多」或底部「书签」里添加，记下当前章节和时间。")
                    )
                } else {
                    List(bookmarks) { bookmark in
                        Button {
                            onSelect(bookmark.chapterIndex, bookmark.chapterPosition)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(bookmark.chapterName.isEmpty ? "第 \(bookmark.chapterIndex + 1) 章" : bookmark.chapterName)
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                    .lineLimit(2)
                                Text("第 \(bookmark.chapterIndex + 1) 章 · \(LocalAudiobook.formatTime(Double(bookmark.chapterPosition) / 1_000))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                                if !bookmark.content.isEmpty {
                                    Text(bookmark.content)
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) { Task { await activity.removeBookmark(bookmark) } }
                        }
                    }
                }
            }
            .navigationTitle("书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭", action: onClose) } }
        }
    }
}

/// 跳过片头片尾（按书存秒数）。
private struct LocalAudiobookCreditsSheet: View {
    @State private var opening: Int
    @State private var closing: Int
    let onSave: (Int, Int) -> Void
    let onClose: () -> Void

    init(opening: Int, closing: Int, onSave: @escaping (Int, Int) -> Void, onClose: @escaping () -> Void) {
        _opening = State(initialValue: opening)
        _closing = State(initialValue: closing)
        self.onSave = onSave
        self.onClose = onClose
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    Stepper(value: $opening, in: 0...LocalAudiobook.maxCreditsSeconds, step: 5) {
                        Text("片头 \(opening) 秒")
                    }
                    Stepper(value: $closing, in: 0...LocalAudiobook.maxCreditsSeconds, step: 5) {
                        Text("片尾 \(closing) 秒")
                    }
                } footer: {
                    Text("只对这本书生效：换章时从片头之后开始放，放到片尾就接着下一章。章比片头加片尾还短时不跳。设为 0 不跳过。")
                }
            }
            .navigationTitle("跳过片头片尾")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: onClose) }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { onSave(opening, closing) } }
            }
        }
    }
}

/// 自定义倍速（0.5× 到 3×，每格 0.05×）。
private struct LocalAudiobookRateSheet: View {
    @State private var rate: Double
    let onSave: (Float) -> Void
    let onClose: () -> Void

    init(rate: Float, onSave: @escaping (Float) -> Void, onClose: @escaping () -> Void) {
        _rate = State(initialValue: Double(rate))
        self.onSave = onSave
        self.onClose = onClose
    }

    private var range: ClosedRange<Double> {
        Double(LocalAudiobookPlayer.rateRange.lowerBound)...Double(LocalAudiobookPlayer.rateRange.upperBound)
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    Text(LocalAudiobookPlayerView.rateText(Float(rate)))
                        .font(.title2.monospacedDigit().weight(.semibold))
                        .frame(maxWidth: .infinity)
                    Slider(value: $rate, in: range, step: 0.05)
                        .tint(ReadingTheme.accent)
                        .accessibilityLabel("播放速度")
                        .accessibilityValue(LocalAudiobookPlayerView.rateText(Float(rate)))
                    Stepper("微调", value: $rate, in: range, step: 0.05)
                }
            }
            .navigationTitle("自定义倍速")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: onClose) }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { onSave(Float((rate * 100).rounded() / 100)) } }
            }
        }
    }
}

/// 自定义睡眠定时（1 分钟到 8 小时）。
private struct LocalAudiobookSleepSheet: View {
    @State private var minutes = 20
    let onStart: (Int) -> Void
    let onClose: () -> Void

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    Stepper(value: $minutes, in: 1...480, step: 1) {
                        Text(minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分钟" : "\(minutes) 分钟")
                    }
                    Stepper("每次 10 分钟", value: $minutes, in: 1...480, step: 10)
                } footer: {
                    Text("暂停时不计时。")
                }
            }
            .navigationTitle("自定义定时")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: onClose) }
                ToolbarItem(placement: .confirmationAction) { Button("开始") { onStart(minutes) } }
            }
        }
    }
}

/// 收起播放页后底栏上方的有声书迷你播放条（参考 Yuedu 的 NowPlayingPopup）：封面、书名、章节、播放 / 暂停、停止，轻点回到播放页。
struct LocalAudiobookMiniPlayer: View {
    @ObservedObject private var player = LocalAudiobookPlayer.shared
    @ObservedObject private var readAloud = ReadAloudSession.shared
    @ObservedObject private var speech = ReaderSpeechController.shared
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel

    private var isVisible: Bool { !player.isClosed && player.book != nil && player.visiblePages == 0 }
    /// 朗读的全局播放条也在：叠在它上面。
    private var readAloudBarVisible: Bool {
        readAloud.isDetached && readAloud.visibleReaders == 0 && speech.isActive && readAloud.book != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if isVisible, let book = player.book {
                bar(book)
                    .padding(.horizontal, 12)
                    .padding(.bottom, readAloudBarVisible ? 134 : 62)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: isVisible)
        .onReceive(library.$books) { books in
            // 这本书移出书架、文件删掉了：停下。
            guard let current = player.book, !player.isClosed else { return }
            // 在线有声书（音频书源）可以不在书架上就听：只有本地书被移出书架时才停下。
            if !player.isOnline, !books.contains(where: { $0.bookUrl == current.bookUrl }) { player.close() }
        }
        .fullScreenCover(item: $player.reopenRequest) { request in
            ReadingNavigationStack {
                LocalAudiobookPlayerView(book: library.books.first(where: { $0.bookUrl == request.book.bookUrl }) ?? request.book)
            }
            .environmentObject(library)
            .environmentObject(sourceLibrary)
            .environmentObject(replaceRules)
            .environmentObject(activity)
        }
    }

    private func bar(_ book: Book) -> some View {
        HStack(spacing: 10) {
            Button { player.reopenRequest = LocalAudiobookReopenRequest(book: book) } label: {
                HStack(spacing: 10) {
                    Group {
                        if let artwork = player.artwork {
                            Image(uiImage: artwork).resizable().scaledToFill()
                        } else {
                            Image(systemName: "headphones")
                                .font(.title3)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Color.secondary.opacity(0.15))
                        }
                    }
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(player.currentTitle.isEmpty ? "有声书" : player.currentTitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("正在播放《\(book.name)》\(player.currentTitle)，轻点打开播放页")
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
            Button { player.skip(by: 15) } label: {
                Image(systemName: "goforward.15")
                    .font(.body)
                    .frame(width: 34, height: 40)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("快进 15 秒")
            Button { player.close() } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .frame(width: 30, height: 40)
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .accessibilityLabel("停止播放")
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        .accessibilityIdentifier("audiobook.miniPlayer")
    }
}

/// 有声书的目录（每章一项，正在听的打勾）。
private struct LocalAudiobookChapterList: View {
    @ObservedObject var player: LocalAudiobookPlayer
    let onClose: () -> Void

    var body: some View {
        ReadingNavigationStack {
            ScrollViewReader { proxy in
                List(Array(player.chapters.enumerated()), id: \.offset) { item in
                    Button {
                        player.select(chapter: item.offset)
                        onClose()
                    } label: {
                        HStack(spacing: 12) {
                            Text("\(item.offset + 1)")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                                .frame(width: 36, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.element.title)
                                    .foregroundColor(.primary)
                                    .lineLimit(2)
                                if let duration = item.element.duration {
                                    Text(LocalAudiobook.formatTime(duration))
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            if item.offset == player.currentIndex {
                                Image(systemName: player.isPlaying ? "waveform" : "checkmark")
                                    .foregroundColor(ReadingTheme.accent)
                            }
                        }
                    }
                    .id(item.offset)
                }
                .listStyle(.plain)
                .onAppear { proxy.scrollTo(player.currentIndex, anchor: .center) }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭", action: onClose) }
            }
        }
    }
}


// MARK: - 书源书的阅读入口

/// 书源书打开时用哪个界面：音频书源的书（有声书）用有声书播放器（锁屏控制、后台播放、迷你播放条、
/// 倍速、定时），其余用阅读页。以前音频书源的书也进阅读页，正文那一步还会把整个音频文件当网页下载。
struct SourceBookReaderView: View {
    let book: Book
    let chapters: [BookChapter]
    let initialIndex: Int
    let source: BookSource

    var body: some View {
        if Self.playsAsAudiobook(book: book, source: source) {
            LocalAudiobookPlayerView(book: book, initialChapter: initialIndex, onlineChapters: chapters, source: source)
        } else {
            ReaderView(book: book, chapters: chapters, initialIndex: initialIndex, source: source)
        }
    }

    /// 书的类型是音频（书源类型 1 加入的书是类型位 32），或还没定类型而书源是音频书源。
    static func playsAsAudiobook(book: Book, source: BookSource) -> Bool {
        guard book.origin != "local" else { return false }
        if book.typeFlags & 32 != 0 { return true }
        return book.type == 0 && source.bookSourceType == 1
    }
}

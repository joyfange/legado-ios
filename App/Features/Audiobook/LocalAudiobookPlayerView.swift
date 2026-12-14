import AVFoundation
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
// （Info.plist 已有后台音频）。关掉播放页时停止并保存进度。

@MainActor
final class LocalAudiobookPlayer: ObservableObject {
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

    static let rates: [Float] = [0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    private static let rateKey = "localAudiobookRate"
    private static var storedRate: Float {
        let value = UserDefaults.standard.double(forKey: rateKey)
        return value > 0 ? Float(value) : 1
    }

    /// 保存进度：第几章、这一章的标题、章内毫秒数。
    var onSaveProgress: ((Int, String, Int) -> Void)?

    private let player = AVPlayer()
    private var book: Book?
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
    private(set) var isClosed = false
    private var openGeneration = 0
    /// 用户要它在放（按了播放、换章接着放）。电话、Siri 打断结束后只有这时才自动接着放；
    /// 用户暂停、定时关闭、拔掉耳机后不接着放。
    private var intendsToPlay = false
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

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

    var canGoPrevious: Bool { currentIndex > 0 || elapsed > 3 }
    var canGoNext: Bool { currentIndex + 1 < chapters.count }

    // MARK: 打开

    func open(book: Book, fileURL: URL, chapter: Int, positionMs: Int) {
        // 播放页消失后又出现（SwiftUI 有时会这样）：重新打开，不再是一个按了没反应的空播放器。
        isClosed = false
        openGeneration &+= 1
        let generation = openGeneration
        self.book = book
        self.fileURL = fileURL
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
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets = []
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: 播放

    func togglePlay() {
        if isPlaying {
            intendsToPlay = false
            player.pause()
            saveProgress(force: true)
        } else {
            guard !isClosed, chapters.indices.contains(currentIndex) else { return }
            // 整本听完了（进度停在最后一章末尾）：从这一章开头重新放，不再按了播放没反应。
            if duration > 0, elapsed >= duration - 1, !canGoNext {
                seek(toChapterTime: 0)
            }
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
        load(chapter: currentIndex + 1, at: 0, play: true)
    }

    /// 上一章：这一章已经听了几秒时先回到开头。
    func previous() {
        if elapsed > 3 || currentIndex == 0 {
            seek(toChapterTime: 0)
        } else {
            load(chapter: currentIndex - 1, at: 0, play: true)
        }
    }

    func select(chapter index: Int) {
        guard chapters.indices.contains(index) else { return }
        load(chapter: index, at: 0, play: true)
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

    private func load(chapter index: Int, at seconds: Double, play: Bool) {
        guard chapters.indices.contains(index), let fileURL else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        let chapter = chapters[index]
        currentIndex = index
        elapsed = max(0, seconds)
        duration = chapter.duration ?? 0
        isLoading = true
        errorMessage = nil
        Task { @MainActor in
            let url: URL
            do {
                url = try await self.playableURL(for: index, chapter: chapter, archive: fileURL)
            } catch {
                guard self.loadGeneration == generation, !self.isClosed else { return }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
                return
            }
            guard self.loadGeneration == generation, !self.isClosed else { return }
            if self.loadedFileURL != url {
                let item = AVPlayerItem(url: url)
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
        if !isArchive, chapters.count > 1 {
            // 单个文件里按章节标记换章。
            let index = LocalAudiobook.chapterIndex(forTime: absolute, chapters: chapters)
            if index != currentIndex {
                let finished = currentIndex
                currentIndex = index
                duration = chapters[index].duration ?? 0
                if stopsAtChapterEnd, index > finished {
                    stopsAtChapterEnd = false
                    intendsToPlay = false
                    player.pause()
                    seek(toChapterTime: 0)
                }
                saveProgress(force: true)
            }
        }
        let start = chapters[currentIndex].start ?? 0
        elapsed = max(0, absolute - start)
        if duration <= 0, let itemDuration = player.currentItem?.duration.seconds, itemDuration.isFinite, itemDuration > 0 {
            duration = max(0, itemDuration - start)
        }
        if isPlaying { saveProgress(force: false) }
        updateNowPlaying()
    }

    private func itemDidEnd() {
        guard !isClosed else { return }
        if isArchive, canGoNext {
            if stopsAtChapterEnd {
                stopsAtChapterEnd = false
                intendsToPlay = false
                load(chapter: currentIndex + 1, at: 0, play: false)
            } else {
                load(chapter: currentIndex + 1, at: 0, play: true)
            }
        } else {
            // 听完了：进度停在最后（再按播放从这一章开头放）。「本章结束」也算到了。
            stopsAtChapterEnd = false
            intendsToPlay = false
            if duration > 0 { elapsed = duration }
            saveProgress(force: true)
            updateNowPlaying()
        }
    }

    private func saveProgress(force: Bool) {
        guard chapters.indices.contains(currentIndex), !isClosed else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastSavedAt) >= 5 else { return }
        lastSavedAt = now
        onSaveProgress?(currentIndex, chapters[currentIndex].title, Int((elapsed * 1_000).rounded()))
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

// MARK: - 播放页

struct LocalAudiobookPlayerView: View {
    let book: Book
    /// 从目录点进来时从这一章开头听；nil 时从书架记录的进度接着听。
    var initialChapter: Int? = nil

    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var player = LocalAudiobookPlayer()
    @State private var showsChapters = false
    @State private var scrubbing: Double?

    private var storedBook: Book {
        library.books.first { $0.bookUrl == book.bookUrl } ?? book
    }

    var body: some View {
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
            Spacer(minLength: 12)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .navigationBarHidden(true)
        .onAppear(perform: start)
        .onDisappear {
            player.close()
            activity.cancelReading(book)
        }
        .sheet(isPresented: $showsChapters) {
            LocalAudiobookChapterList(player: player) { showsChapters = false }
        }
    }

    private func start() {
        LegadoCrashLog.mark("有声书打开《\(book.name)》")
        ReaderOpenSignal.ready = true
        activity.beginReading(book)
        guard let fileURL = LocalAudiobook.fileURL(of: book) else { return }
        let current = storedBook
        let chapter = initialChapter ?? current.durChapterIndex
        let position = initialChapter == nil ? current.durChapterPos : 0
        player.onSaveProgress = { index, title, milliseconds in
            let target = book
            let chapter = BookChapter(url: "audio:\(index)", title: title, bookUrl: target.bookUrl, index: index)
            Task {
                await library.updateProgress(for: target, chapter: chapter, position: milliseconds)
                // 关掉播放页时最后那次保存晚于 cancelReading 执行：不能又开出一段计时
                // （以前下次打开时把关页以来的几个小时都记成收听时长）。
                if UserDefaults.standard.object(forKey: "enableReadRecord") as? Bool ?? true {
                    await activity.checkpointIfReading(target)
                }
            }
        }
        player.open(book: current, fileURL: fileURL, chapter: chapter, positionMs: position)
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
            .accessibilityLabel("关闭")
            Spacer()
            Text("有声书")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.secondary)
            Spacer()
            Button { showsChapters = true } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(player.chapters.isEmpty)
            .accessibilityLabel("目录")
        }
        .foregroundColor(.primary)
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
                Text(player.duration > 0 ? "-" + LocalAudiobook.formatTime(max(0, player.duration - (scrubbing ?? player.elapsed))) : "--:--")
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.secondary)
            .accessibilityHidden(true)
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            controlButton("backward.end.fill", label: "上一章", size: 22, enabled: player.canGoPrevious) { player.previous() }
            controlButton("gobackward.15", label: "后退 15 秒", size: 24) { player.skip(by: -15) }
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
            controlButton("goforward.15", label: "快进 15 秒", size: 24) { player.skip(by: 15) }
            controlButton("forward.end.fill", label: "下一章", size: 22, enabled: player.canGoNext) { player.next() }
        }
        .foregroundColor(.primary)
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
        HStack(spacing: 12) {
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
            } label: {
                toolLabel("speedometer", Self.rateText(player.rate))
            }
            .accessibilityLabel("播放速度")
            Menu {
                Button("不定时") { player.cancelSleepTimer() }
                Button("本章结束") { player.stopAtChapterEnd() }
                ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
                    Button("\(minutes) 分钟") { player.startSleepTimer(minutes: minutes) }
                }
            } label: {
                toolLabel("moon.zzz", sleepText)
            }
            .accessibilityLabel("定时关闭")
            Button { showsChapters = true } label: {
                toolLabel("list.bullet", "目录")
            }
            .buttonStyle(.plain)
            .disabled(player.chapters.isEmpty)
        }
        .foregroundColor(.primary)
    }

    private var sleepText: String {
        if player.stopsAtChapterEnd { return "本章结束" }
        if player.sleepMinutesRemaining > 0 { return "\(player.sleepMinutesRemaining) 分钟" }
        return "定时"
    }

    private func toolLabel(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(title).lineLimit(1)
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 40)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
    }

    static func rateText(_ rate: Float) -> String {
        let value = Double(rate)
        let text = value == value.rounded() ? String(format: "%.1f", value) : String(format: "%g", value)
        return text + "×"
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

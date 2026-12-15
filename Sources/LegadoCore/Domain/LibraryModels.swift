import Foundation

public struct Book: Codable, Hashable, Identifiable, Sendable {
    public var bookUrl: String
    public var tocUrl: String
    public var origin: String
    public var originName: String
    public var name: String
    public var author: String
    public var kind: String?
    public var customTag: String?
    public var coverUrl: String?
    public var customCoverUrl: String?
    public var intro: String?
    public var customIntro: String?
    public var charset: String?
    public var type: Int
    public var group: Int64
    public var latestChapterTitle: String?
    public var latestChapterTime: Int64
    public var lastCheckTime: Int64
    public var lastCheckCount: Int
    public var totalChapterNum: Int
    public var durChapterTitle: String?
    public var durChapterIndex: Int
    public var durVolumeIndex: Int
    public var chapterInVolumeIndex: Int
    public var durChapterPos: Int
    public var durChapterTime: Int64
    public var wordCount: String?
    public var canUpdate: Bool
    public var order: Int
    public var originOrder: Int
    public var variable: String?
    public var readConfig: BookReadConfig?
    public var syncTime: Int64

    public var id: String { bookUrl }

    public init(bookUrl: String, name: String, author: String = "", origin: String = "local") {
        self.bookUrl = bookUrl
        tocUrl = ""
        self.origin = origin
        originName = ""
        self.name = name
        self.author = author
        kind = nil
        customTag = nil
        coverUrl = nil
        customCoverUrl = nil
        intro = nil
        customIntro = nil
        charset = nil
        type = 0
        group = 0
        latestChapterTitle = nil
        latestChapterTime = 0
        lastCheckTime = 0
        lastCheckCount = 0
        totalChapterNum = 0
        durChapterTitle = nil
        durChapterIndex = 0
        durVolumeIndex = 0
        chapterInVolumeIndex = 0
        durChapterPos = 0
        durChapterTime = 0
        wordCount = nil
        canUpdate = true
        order = 0
        originOrder = 0
        variable = nil
        readConfig = nil
        syncTime = 0
    }

    private enum CodingKeys: String, CodingKey {
        case bookUrl, tocUrl, origin, originName, name, author, kind, customTag, coverUrl, customCoverUrl
        case intro, customIntro, charset, type, group, latestChapterTitle, latestChapterTime, lastCheckTime
        case lastCheckCount, totalChapterNum, durChapterTitle, durChapterIndex, durVolumeIndex
        case chapterInVolumeIndex, durChapterPos, durChapterTime, wordCount, canUpdate, order, originOrder
        case variable, readConfig, syncTime
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        bookUrl = try value.decodeIfPresent(String.self, forKey: .bookUrl) ?? ""
        tocUrl = try value.decodeIfPresent(String.self, forKey: .tocUrl) ?? ""
        origin = try value.decodeIfPresent(String.self, forKey: .origin) ?? "local"
        originName = try value.decodeIfPresent(String.self, forKey: .originName) ?? ""
        name = try value.decodeIfPresent(String.self, forKey: .name) ?? ""
        author = try value.decodeIfPresent(String.self, forKey: .author) ?? ""
        kind = try value.decodeIfPresent(String.self, forKey: .kind)
        customTag = try value.decodeIfPresent(String.self, forKey: .customTag)
        coverUrl = try value.decodeIfPresent(String.self, forKey: .coverUrl)
        customCoverUrl = try value.decodeIfPresent(String.self, forKey: .customCoverUrl)
        intro = try value.decodeIfPresent(String.self, forKey: .intro)
        customIntro = try value.decodeIfPresent(String.self, forKey: .customIntro)
        charset = try value.decodeIfPresent(String.self, forKey: .charset)
        type = try value.decodeIfPresent(Int.self, forKey: .type) ?? 0
        group = try value.decodeIfPresent(Int64.self, forKey: .group) ?? 0
        latestChapterTitle = try value.decodeIfPresent(String.self, forKey: .latestChapterTitle)
        latestChapterTime = try value.decodeIfPresent(Int64.self, forKey: .latestChapterTime) ?? 0
        lastCheckTime = try value.decodeIfPresent(Int64.self, forKey: .lastCheckTime) ?? 0
        lastCheckCount = try value.decodeIfPresent(Int.self, forKey: .lastCheckCount) ?? 0
        totalChapterNum = try value.decodeIfPresent(Int.self, forKey: .totalChapterNum) ?? 0
        durChapterTitle = try value.decodeIfPresent(String.self, forKey: .durChapterTitle)
        durChapterIndex = try value.decodeIfPresent(Int.self, forKey: .durChapterIndex) ?? 0
        durVolumeIndex = try value.decodeIfPresent(Int.self, forKey: .durVolumeIndex) ?? 0
        chapterInVolumeIndex = try value.decodeIfPresent(Int.self, forKey: .chapterInVolumeIndex) ?? 0
        durChapterPos = try value.decodeIfPresent(Int.self, forKey: .durChapterPos) ?? 0
        durChapterTime = try value.decodeIfPresent(Int64.self, forKey: .durChapterTime) ?? 0
        wordCount = try value.decodeIfPresent(String.self, forKey: .wordCount)
        canUpdate = try value.decodeIfPresent(Bool.self, forKey: .canUpdate) ?? true
        order = try value.decodeIfPresent(Int.self, forKey: .order) ?? 0
        originOrder = try value.decodeIfPresent(Int.self, forKey: .originOrder) ?? 0
        variable = try value.decodeIfPresent(String.self, forKey: .variable)
        readConfig = try value.decodeIfPresent(BookReadConfig.self, forKey: .readConfig)
        syncTime = try value.decodeIfPresent(Int64.self, forKey: .syncTime) ?? 0
    }
}

public struct BookReadConfig: Codable, Hashable, Sendable {
    /// Serialized EPUB locator, independent of the device's font size and pagination.
    public var epubLocation: String?
    public var reverseToc = false
    public var pageAnim: Int?
    public var reSegment = false
    public var imageStyle: String?
    public var useReplaceRule: Bool?
    public var delTag: Int64 = 0
    public var ttsEngine: String?
    public var splitLongChapter = true
    public var readSimulating = false
    public var startDate: String?
    public var startChapter: Int?
    public var dailyChapters = 3
    public var openCredits = 0
    public var closeCredits = 0
    public var playMode = 0
    public var playSpeed: Float = 1

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case reverseToc, pageAnim, reSegment, imageStyle, useReplaceRule, delTag, ttsEngine
        case splitLongChapter, readSimulating, startDate, startChapter, dailyChapters
        case openCredits, closeCredits, playMode, playSpeed, epubLocation
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        epubLocation = try value.decodeIfPresent(String.self, forKey: .epubLocation)
        reverseToc = try value.decodeIfPresent(Bool.self, forKey: .reverseToc) ?? false
        pageAnim = try value.decodeIfPresent(Int.self, forKey: .pageAnim)
        reSegment = try value.decodeIfPresent(Bool.self, forKey: .reSegment) ?? false
        imageStyle = try value.decodeIfPresent(String.self, forKey: .imageStyle)
        useReplaceRule = try value.decodeIfPresent(Bool.self, forKey: .useReplaceRule)
        delTag = try value.decodeIfPresent(Int64.self, forKey: .delTag) ?? 0
        ttsEngine = try value.decodeIfPresent(String.self, forKey: .ttsEngine)
        splitLongChapter = try value.decodeIfPresent(Bool.self, forKey: .splitLongChapter) ?? true
        readSimulating = try value.decodeIfPresent(Bool.self, forKey: .readSimulating) ?? false
        startDate = try value.decodeIfPresent(String.self, forKey: .startDate)
        startChapter = try value.decodeIfPresent(Int.self, forKey: .startChapter)
        dailyChapters = try value.decodeIfPresent(Int.self, forKey: .dailyChapters) ?? 3
        openCredits = try value.decodeIfPresent(Int.self, forKey: .openCredits) ?? 0
        closeCredits = try value.decodeIfPresent(Int.self, forKey: .closeCredits) ?? 0
        playMode = try value.decodeIfPresent(Int.self, forKey: .playMode) ?? 0
        playSpeed = try value.decodeIfPresent(Float.self, forKey: .playSpeed) ?? 1
    }
}

public struct BookGroup: Codable, Hashable, Identifiable, Sendable {
    public static let idRoot: Int64 = -100
    public static let idAll: Int64 = -1
    public static let idLocal: Int64 = -2
    public static let idAudio: Int64 = -3
    public static let idNetNone: Int64 = -4
    public static let idLocalNone: Int64 = -5
    public static let idVideo: Int64 = -6
    public static let idError: Int64 = -11
    /// 智能书架：按阅读状态自动归类，不需要手动放书。
    public static let idReading: Int64 = -21
    public static let idWantToRead: Int64 = -22
    public static let idFinished: Int64 = -23
    public static let idDownloaded: Int64 = -24

    public var groupId: Int64
    public var groupName: String
    public var cover: String?
    public var order: Int
    public var enableRefresh: Bool
    public var show: Bool
    public var bookSort: Int
    public var onlyUpdateRead: Bool

    public var id: Int64 { groupId }

    public init(
        groupId: Int64,
        groupName: String,
        cover: String? = nil,
        order: Int = 0,
        enableRefresh: Bool = true,
        show: Bool = true,
        bookSort: Int = -1,
        onlyUpdateRead: Bool = false
    ) {
        self.groupId = groupId
        self.groupName = groupName
        self.cover = cover
        self.order = order
        self.enableRefresh = enableRefresh
        self.show = show
        self.bookSort = bookSort
        self.onlyUpdateRead = onlyUpdateRead
    }
}

public struct BookChapter: Codable, Hashable, Identifiable, Sendable {
    public var url: String
    public var title: String
    public var isVolume: Bool
    public var baseUrl: String
    public var bookUrl: String
    public var index: Int
    public var isVip: Bool
    public var isPay: Bool
    public var resourceUrl: String?
    public var tag: String?
    public var wordCount: String?
    public var start: Int64?
    public var end: Int64?
    public var startFragmentId: String?
    public var endFragmentId: String?
    public var variable: String?
    public var imageURL: String?

    public var id: String { "\(bookUrl)\u{0}\(url)" }

    public init(url: String, title: String, bookUrl: String, index: Int) {
        self.url = url
        self.title = title
        isVolume = false
        baseUrl = ""
        self.bookUrl = bookUrl
        self.index = index
        isVip = false
        isPay = false
    }

    private enum CodingKeys: String, CodingKey {
        case url, title, isVolume, baseUrl, bookUrl, index, isVip, isPay, resourceUrl, tag, wordCount
        case start, end, startFragmentId, endFragmentId, variable, imgUrl, imageURL
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        url = try value.decodeIfPresent(String.self, forKey: .url) ?? ""
        title = try value.decodeIfPresent(String.self, forKey: .title) ?? ""
        isVolume = try value.decodeIfPresent(Bool.self, forKey: .isVolume) ?? false
        baseUrl = try value.decodeIfPresent(String.self, forKey: .baseUrl) ?? ""
        bookUrl = try value.decodeIfPresent(String.self, forKey: .bookUrl) ?? ""
        index = try value.decodeIfPresent(Int.self, forKey: .index) ?? 0
        isVip = try value.decodeIfPresent(Bool.self, forKey: .isVip) ?? false
        isPay = try value.decodeIfPresent(Bool.self, forKey: .isPay) ?? false
        resourceUrl = try value.decodeIfPresent(String.self, forKey: .resourceUrl)
        tag = try value.decodeIfPresent(String.self, forKey: .tag)
        wordCount = try value.decodeIfPresent(String.self, forKey: .wordCount)
        start = try value.decodeIfPresent(Int64.self, forKey: .start)
        end = try value.decodeIfPresent(Int64.self, forKey: .end)
        startFragmentId = try value.decodeIfPresent(String.self, forKey: .startFragmentId)
        endFragmentId = try value.decodeIfPresent(String.self, forKey: .endFragmentId)
        variable = try value.decodeIfPresent(String.self, forKey: .variable)
        imageURL = try value.decodeIfPresent(String.self, forKey: .imgUrl)
            ?? value.decodeIfPresent(String.self, forKey: .imageURL)
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.container(keyedBy: CodingKeys.self)
        try value.encode(url, forKey: .url)
        try value.encode(title, forKey: .title)
        try value.encode(isVolume, forKey: .isVolume)
        try value.encode(baseUrl, forKey: .baseUrl)
        try value.encode(bookUrl, forKey: .bookUrl)
        try value.encode(index, forKey: .index)
        try value.encode(isVip, forKey: .isVip)
        try value.encode(isPay, forKey: .isPay)
        try value.encodeIfPresent(resourceUrl, forKey: .resourceUrl)
        try value.encodeIfPresent(tag, forKey: .tag)
        try value.encodeIfPresent(wordCount, forKey: .wordCount)
        try value.encodeIfPresent(start, forKey: .start)
        try value.encodeIfPresent(end, forKey: .end)
        try value.encodeIfPresent(startFragmentId, forKey: .startFragmentId)
        try value.encodeIfPresent(endFragmentId, forKey: .endFragmentId)
        try value.encodeIfPresent(variable, forKey: .variable)
        try value.encodeIfPresent(imageURL, forKey: .imgUrl)
    }
}

public struct Bookmark: Codable, Hashable, Identifiable, Sendable {
    public var epubLocation: String?
    /// 本地书的格式（`Book.localFormat`）：区分同名同作者的不同格式。书源书、旧书签为 nil。
    public var bookFormat: String?
    public var time: Int64
    public var bookName: String
    public var bookAuthor: String
    public var chapterIndex: Int
    public var chapterPosition: Int
    public var chapterName: String
    public var bookText: String
    public var content: String

    public var id: Int64 { time }

    public init(time: Int64, bookName: String, bookAuthor: String = "") {
        self.time = time
        self.bookName = bookName
        self.bookAuthor = bookAuthor
        chapterIndex = 0
        chapterPosition = 0
        chapterName = ""
        bookText = ""
        content = ""
    }

    private enum CodingKeys: String, CodingKey {
        case time, bookName, bookAuthor, chapterIndex, chapterPos, chapterPosition
        case chapterName, bookText, content, epubLocation, bookFormat
    }

    public func resolvedChapterIndex(in chapters: [BookChapter]) -> Int? {
        if !chapterName.isEmpty,
           let index = chapters.firstIndex(where: { !$0.isVolume && $0.title == chapterName }) {
            return index
        }
        return chapters.firstIndex(where: { !$0.isVolume && $0.index == chapterIndex })
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        epubLocation = try values.decodeIfPresent(String.self, forKey: .epubLocation)
        bookFormat = try values.decodeIfPresent(String.self, forKey: .bookFormat)
        time = try values.decodeIfPresent(Int64.self, forKey: .time) ?? Int64(Date().timeIntervalSince1970 * 1_000)
        bookName = try values.decodeIfPresent(String.self, forKey: .bookName) ?? ""
        bookAuthor = try values.decodeIfPresent(String.self, forKey: .bookAuthor) ?? ""
        chapterIndex = try values.decodeIfPresent(Int.self, forKey: .chapterIndex) ?? 0
        chapterPosition = try values.decodeIfPresent(Int.self, forKey: .chapterPos)
            ?? values.decodeIfPresent(Int.self, forKey: .chapterPosition)
            ?? 0
        chapterName = try values.decodeIfPresent(String.self, forKey: .chapterName) ?? ""
        bookText = try values.decodeIfPresent(String.self, forKey: .bookText) ?? ""
        content = try values.decodeIfPresent(String.self, forKey: .content) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(epubLocation, forKey: .epubLocation)
        try values.encodeIfPresent(bookFormat, forKey: .bookFormat)
        try values.encode(time, forKey: .time)
        try values.encode(bookName, forKey: .bookName)
        try values.encode(bookAuthor, forKey: .bookAuthor)
        try values.encode(chapterIndex, forKey: .chapterIndex)
        try values.encode(chapterPosition, forKey: .chapterPos)
        try values.encode(chapterName, forKey: .chapterName)
        try values.encode(bookText, forKey: .bookText)
        try values.encode(content, forKey: .content)
    }
}

public struct ReadRecord: Codable, Hashable, Identifiable, Sendable {
    public var deviceId: String
    public var bookName: String
    public var readTime: Int64
    public var lastRead: Int64
    public var dailyReadTimes: [String: Int64]

    public var id: String { "\(deviceId)\u{0}\(bookName)" }

    public init(
        deviceId: String,
        bookName: String,
        readTime: Int64 = 0,
        lastRead: Int64? = nil,
        dailyReadTimes: [String: Int64] = [:]
    ) {
        self.deviceId = deviceId
        self.bookName = bookName
        self.readTime = readTime
        self.lastRead = lastRead ?? Int64(Date().timeIntervalSince1970 * 1_000)
        self.dailyReadTimes = dailyReadTimes
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId, bookName, readTime, lastRead, dailyReadTimes
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try values.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        bookName = try values.decodeIfPresent(String.self, forKey: .bookName) ?? ""
        readTime = try values.decodeIfPresent(Int64.self, forKey: .readTime) ?? 0
        lastRead = try values.decodeIfPresent(Int64.self, forKey: .lastRead) ?? 0
        dailyReadTimes = try values.decodeIfPresent([String: Int64].self, forKey: .dailyReadTimes) ?? [:]
    }
}

public struct ReadRecordSummary: Hashable, Identifiable, Sendable {
    public var bookName: String
    public var readTime: Int64
    public var lastRead: Int64

    public var id: String { bookName }

    public init(bookName: String, readTime: Int64, lastRead: Int64) {
        self.bookName = bookName
        self.readTime = readTime
        self.lastRead = lastRead
    }
}

public struct ReplaceRule: Codable, Hashable, Identifiable, Sendable {
    public var id: Int64
    public var name: String
    public var group: String?
    public var pattern: String
    public var replacement: String
    public var scope: String?
    public var scopeTitle: Bool
    public var scopeContent: Bool
    public var excludeScope: String?
    public var isEnabled: Bool
    public var isRegex: Bool
    public var timeoutMillisecond: Int64
    public var sortOrder: Int

    public init(id: Int64, name: String, pattern: String, replacement: String = "") {
        self.id = id
        self.name = name
        self.pattern = pattern
        self.replacement = replacement
        scopeTitle = false
        scopeContent = true
        isEnabled = true
        isRegex = true
        timeoutMillisecond = 3_000
        sortOrder = Int.min
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, group, pattern, replacement, scope, scopeTitle, scopeContent
        case excludeScope, isEnabled, isRegex, timeoutMillisecond, sortOrder, order
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(Int64.self, forKey: .id) ?? Int64(Date().timeIntervalSince1970 * 1_000)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        group = try values.decodeIfPresent(String.self, forKey: .group)
        pattern = try values.decodeIfPresent(String.self, forKey: .pattern) ?? ""
        replacement = try values.decodeIfPresent(String.self, forKey: .replacement) ?? ""
        scope = try values.decodeIfPresent(String.self, forKey: .scope)
        scopeTitle = try values.decodeIfPresent(Bool.self, forKey: .scopeTitle) ?? false
        scopeContent = try values.decodeIfPresent(Bool.self, forKey: .scopeContent) ?? true
        excludeScope = try values.decodeIfPresent(String.self, forKey: .excludeScope)
        isEnabled = try values.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        isRegex = try values.decodeIfPresent(Bool.self, forKey: .isRegex) ?? true
        timeoutMillisecond = try values.decodeIfPresent(Int64.self, forKey: .timeoutMillisecond) ?? 3_000
        sortOrder = try values.decodeIfPresent(Int.self, forKey: .sortOrder)
            ?? values.decodeIfPresent(Int.self, forKey: .order)
            ?? Int.min
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encodeIfPresent(group, forKey: .group)
        try values.encode(pattern, forKey: .pattern)
        try values.encode(replacement, forKey: .replacement)
        try values.encodeIfPresent(scope, forKey: .scope)
        try values.encode(scopeTitle, forKey: .scopeTitle)
        try values.encode(scopeContent, forKey: .scopeContent)
        try values.encodeIfPresent(excludeScope, forKey: .excludeScope)
        try values.encode(isEnabled, forKey: .isEnabled)
        try values.encode(isRegex, forKey: .isRegex)
        try values.encode(timeoutMillisecond, forKey: .timeoutMillisecond)
        try values.encode(sortOrder, forKey: .order)
    }
}

extension Book {
    /// 书源类型（0 文本、1 音频、2 图片 / 漫画、3 文件、4 视频 / 短剧）换算成书籍类型位
    /// （文本 8、音频 32、图片 64、文件 128；短剧 / 视频用 4）。已经是类型位的值原样返回。
    public static func typeFlags(fromSourceType value: Int) -> Int {
        guard value >= 0, value < 8 else { return value }
        switch value {
        case 1: return 32
        case 2: return 64
        case 3: return 128
        case 4: return 4
        default: return 8
        }
    }

    /// 这本书的类型位。搜索 / 发现加入的书以前直接存了书源类型（0~4），这里统一换算，
    /// 音频、漫画、短剧书源的书才能按对应模式打开。
    public var typeFlags: Int { Self.typeFlags(fromSourceType: type) }
}

/// 正文里的一处标注（选中文字后的「高亮 / 底线 / 笔记」，书签列表「重点」分栏）。
/// 位置按书（`bookUrl`）+ 章节文件（`chapterHref`，找不到时用 `spineIndex`）+ 文字范围记：
/// `start` / `length` 是标注时显示文字（替换净化之后）里的偏移，`baseStart` / `baseEnd` 是书的原文里的偏移，
/// 再加上选中的原句 `text` 和前后各一小段文字，规则或排版变了也能按原句找回原处（见 `BookAnnotationAnchor`）。
public struct BookAnnotation: Codable, Hashable, Identifiable, Sendable {
    public enum Style: String, Codable, Sendable, CaseIterable {
        case highlight
        case underline
    }

    /// 标注颜色（和 Yuedu 一样五种）。
    public enum Color: String, Codable, Sendable, CaseIterable {
        case yellow, green, blue, pink, orange

        public var title: String {
            switch self {
            case .yellow: "黄色"
            case .green: "绿色"
            case .blue: "蓝色"
            case .pink: "粉色"
            case .orange: "橙色"
            }
        }

        /// RGB（0...1），界面按它取色。
        public var rgb: (red: Double, green: Double, blue: Double) {
            switch self {
            case .yellow: (red: 1.0, green: 0.8, blue: 0.0)
            case .green: (red: 0.2, green: 0.78, blue: 0.35)
            case .blue: (red: 0.0, green: 0.48, blue: 1.0)
            case .pink: (red: 1.0, green: 0.18, blue: 0.33)
            case .orange: (red: 1.0, green: 0.58, blue: 0.0)
            }
        }
    }

    public var id: String
    public var bookUrl: String
    public var bookName: String
    public var bookAuthor: String
    /// 章节文件在书里的路径（EPUB 的 spine 文件）。
    public var chapterHref: String
    public var spineIndex: Int
    /// 书的目录章节序号和标题（列表显示用）。
    public var chapterIndex: Int
    public var chapterName: String
    public var start: Int
    public var length: Int
    public var baseStart: Int?
    public var baseEnd: Int?
    public var text: String
    public var prefix: String
    public var suffix: String
    public var style: Style
    public var color: Color
    public var note: String?
    public var createdAt: Int64
    public var updatedAt: Int64

    public init(id: String = UUID().uuidString, bookUrl: String, bookName: String = "", bookAuthor: String = "",
                chapterHref: String, spineIndex: Int, chapterIndex: Int = 0, chapterName: String = "",
                start: Int, length: Int, baseStart: Int? = nil, baseEnd: Int? = nil,
                text: String, prefix: String = "", suffix: String = "",
                style: Style = .highlight, color: Color = .yellow, note: String? = nil,
                createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1_000), updatedAt: Int64? = nil) {
        self.id = id
        self.bookUrl = bookUrl
        self.bookName = bookName
        self.bookAuthor = bookAuthor
        self.chapterHref = chapterHref
        self.spineIndex = spineIndex
        self.chapterIndex = chapterIndex
        self.chapterName = chapterName
        self.start = start
        self.length = length
        self.baseStart = baseStart
        self.baseEnd = baseEnd
        self.text = text
        self.prefix = prefix
        self.suffix = suffix
        self.style = style
        self.color = color
        self.note = note
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    public var range: NSRange { NSRange(location: start, length: length) }

    /// 有内容的笔记（空白笔记当作没有）。
    public var trimmedNote: String? {
        guard let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else { return nil }
        return note
    }

    /// 按章节文件、再按位置排（列表、绘制顺序）。
    public static func sorted(_ values: [BookAnnotation]) -> [BookAnnotation] {
        values.sorted {
            if $0.spineIndex != $1.spineIndex { return $0.spineIndex < $1.spineIndex }
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.createdAt < $1.createdAt
        }
    }
}

/// 标注重新定位：章节文字变了（换了替换规则、编辑过正文、书换了版本）时按原句找回位置。
public enum BookAnnotationAnchor {
    /// 记下标注时，原句前后各取多少个字作上下文。
    public static let contextLength = 24

    /// 一段文字范围前后的上下文（UTF-16 偏移）。
    public static func context(of range: NSRange, in text: String) -> (prefix: String, suffix: String) {
        let ns = text as NSString
        guard range.location >= 0, NSMaxRange(range) <= ns.length else { return ("", "") }
        // 上下文只按 UTF-16 逐个比较，截断处不必是完整的字。
        let prefixStart = max(range.location - contextLength, 0)
        let prefixRange = NSRange(location: prefixStart, length: range.location - prefixStart)
        let suffixEnd = min(NSMaxRange(range) + contextLength, ns.length)
        let suffixRange = NSRange(location: NSMaxRange(range), length: suffixEnd - NSMaxRange(range))
        return (ns.substring(with: prefixRange), ns.substring(with: suffixRange))
    }

    /// 标注在 `text` 里的位置：`hint` 处正好是原句就用它；否则找原句出现的每一处，
    /// 按上下文吻合的字数、再按离 `hint` 的远近挑最像的一处。原句已经找不到时返回 nil（不画，列表里仍保留）。
    public static func locate(_ annotation: BookAnnotation, in text: String, hint: Int? = nil) -> NSRange? {
        locate(quote: annotation.text, prefix: annotation.prefix, suffix: annotation.suffix,
               hint: hint ?? annotation.start, in: text)
    }

    public static func locate(quote: String, prefix: String, suffix: String, hint: Int, in text: String) -> NSRange? {
        let ns = text as NSString
        let quoteLength = (quote as NSString).length
        guard quoteLength > 0, quoteLength <= ns.length else { return nil }
        let clampedHint = min(max(hint, 0), ns.length - quoteLength)
        let exact = NSRange(location: clampedHint, length: quoteLength)
        if hint >= 0, hint == clampedHint, ns.substring(with: exact) == quote { return exact }
        var candidates: [NSRange] = []
        var searchRange = NSRange(location: 0, length: ns.length)
        while searchRange.length > 0 {
            let found = ns.range(of: quote, options: [.literal], range: searchRange)
            guard found.location != NSNotFound else { break }
            candidates.append(found)
            if candidates.count >= 500 { break }
            let next = found.location + 1
            searchRange = NSRange(location: next, length: ns.length - next)
        }
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0] }
        let prefixUnits = Array(prefix.utf16)
        let suffixUnits = Array(suffix.utf16)
        func score(_ range: NSRange) -> Int {
            var before = 0
            while before < min(prefixUnits.count, contextLength), range.location - 1 - before >= 0,
                  ns.character(at: range.location - 1 - before) == prefixUnits[prefixUnits.count - 1 - before] {
                before += 1
            }
            var after = 0
            let end = NSMaxRange(range)
            while after < min(suffixUnits.count, contextLength), end + after < ns.length,
                  ns.character(at: end + after) == suffixUnits[after] {
                after += 1
            }
            return before + after
        }
        var best = candidates[0]
        var bestScore = score(best)
        for candidate in candidates.dropFirst() {
            let value = score(candidate)
            if value > bestScore
                || (value == bestScore && abs(candidate.location - hint) < abs(best.location - hint)) {
                best = candidate
                bestScore = value
            }
        }
        return best
    }
}

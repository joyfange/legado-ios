import Foundation
import Testing
@testable import LegadoCore

/// 记录请求的假网络：只认下面列出的地址，其余（尤其是音频文件）一律报错。
private final class AudioFixtureTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    let pages: [String: String]

    init(pages: [String: String]) { self.pages = pages }

    var requests: [String] { lock.withLock { recorded } }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        lock.withLock { recorded.append(url.absoluteString) }
        guard let body = pages[url.absoluteString] else { throw URLError(.fileDoesNotExist) }
        return .init(data: Data(body.utf8), statusCode: 200, headers: [:], finalURL: url)
    }
}

/// 仿照用户的 ASMR 有声书书源（音频书源）写的脱敏夹具：发现页 select 控件、@js 列表规则、
/// 详情 init 返回原始 JSON、目录 `<js>…</js>$.data`、章节地址「播放地址||字幕地址」、正文规则只用 baseUrl。
private let audioSourceJSON = #"""
// 别的应用导出时带的注释
[
  {
    "bookSourceUrl": "https://asmr.fixture.test",
    "bookSourceName": "音频夹具",
    "bookSourceType": "1",
    "customOrder": "2",
    "enabled": "true",
    "respondTime": 180000,
    "header": "{\"User-Agent\":\"Fixture\",\"Referer\":\"https://asmr.fixture.test/\"}",
    "jsLib": "var hosts = ['https://asmr.fixture.test'];\nfunction BaseUrl() { return hosts[0]; }",
    "exploreUrl": "@js:\nvar H = BaseUrl();\nvar items = [];\nitems.push({title: '线路', type: 'select', chars: ['a', 'b'], default: 'a', action: \"java.toast('x')\"});\nitems.push({title: '全部作品', url: H + '/api/works?page={{page}}'});\nJSON.stringify(items);",
    "ruleExplore": {
      "bookList": "@js:\nvar raw = result; if (typeof raw === 'string') raw = JSON.parse(raw);\nvar out = []; for (var i = 0; i < raw.works.length; i++) out.push(JSON.stringify(raw.works[i]));\nout;",
      "name": "$.title",
      "author": "$.circle.name||$.name",
      "bookUrl": "@js:\nvar w = result; if (typeof w === 'string') w = JSON.parse(w);\nBaseUrl() + '/api/workInfo/' + w.source_id;",
      "coverUrl": "$.mainCoverUrl"
    },
    "ruleBookInfo": {
      "init": "@js:\nvar w = result; if (typeof w === 'string') { try { w = JSON.parse(w); } catch (e) { w = {}; } }\nif (w && w.id) java.put('workId', String(w.id));\nresult;",
      "name": "$.title",
      "author": "$.circle.name||$.name",
      "intro": "@js:\nvar w = result; if (typeof w === 'string') w = JSON.parse(w);\n'时长：' + w.duration;",
      "tocUrl": "@js:\nvar w = result; if (typeof w === 'string') w = JSON.parse(w);\nBaseUrl() + '/api/tracks/' + w.id + '?v=2';"
    },
    "ruleToc": {
      "chapterList": "<js>\nvar raw = result; if (typeof raw === 'string') raw = JSON.parse(raw);\nvar list = [];\nfunction walk(nodes, prefix) {\n  for (var i = 0; i < nodes.length; i++) {\n    var n = nodes[i];\n    var p = prefix ? prefix + '/' + n.title : n.title;\n    if (n.children) { walk(n.children, p); continue; }\n    if (n.type != 'audio') continue;\n    var u = n.mediaStreamUrl;\n    var stem = n.title.replace(/\\.mp3$/, '');\n    for (var j = 0; j < nodes.length; j++) {\n      if (nodes[j].type == 'text' && nodes[j].title.indexOf(stem) == 0) u = u + '||' + nodes[j].mediaDownloadUrl;\n    }\n    list.push({ title: p.replace(/\\.mp3$/, ''), url: u });\n  }\n}\nwalk(raw, '');\nJSON.stringify({ data: list });\n</js>$.data",
      "chapterName": "$.title",
      "chapterUrl": "$.url",
    },
    "ruleContent": {
      "content": "@js:\nvar u = String(baseUrl || ''); var i = u.indexOf('||'); if (i > 0) u = u.substring(0, i);\nu;",
      "subContent": "@js:\nvar u = String(baseUrl || ''); var i = u.indexOf('||');\ni > 0 ? u.substring(i + 2) : '';"
    },
  },
]
"""#

private let audioPages: [String: String] = [
    "https://asmr.fixture.test/api/works?page=1": #"{"works":[{"id":1707990,"source_id":"RJ01707990","title":"测试作品","name":"社团","circle":{"name":"社团甲"},"mainCoverUrl":"https://img.fixture.test/c.jpg"}]}"#,
    "https://asmr.fixture.test/api/workInfo/RJ01707990": #"{"id":1707990,"title":"测试作品","circle":{"name":"社团甲"},"duration":3600}"#,
    "https://asmr.fixture.test/api/tracks/1707990?v=2": #"[{"type":"folder","title":"本編","children":[{"type":"audio","title":"01 开场.mp3","mediaStreamUrl":"https://media.fixture.test/stream/01.mp3"},{"type":"text","title":"01 开场.vtt","mediaDownloadUrl":"https://media.fixture.test/01.vtt"},{"type":"audio","title":"02 正篇.mp3","mediaStreamUrl":"https://media.fixture.test/stream/02.mp3"}]}]"#
]

struct AudioSourceAndImportTests {
    // MARK: 有声书书源

    @Test func audioSourceImportsWithCommentsTrailingCommasAndStringTypes() throws {
        let sources = try BookSourceImporter().decode(Data(audioSourceJSON.utf8))
        let source = try #require(sources.first)
        #expect(source.bookSourceType == 1)
        #expect(source.customOrder == 2)
        #expect(source.enabled)
        let listRule = source.ruleToc?.chapterList ?? ""
        let startsWithScript = listRule.hasPrefix("<js>")
        #expect(startsWithScript)
    }

    @Test func audioSourceRunsExploreDetailTocAndResolvesStreamsWithoutDownloadingAudio() async throws {
        let source = try #require(BookSourceImporter().decode(Data(audioSourceJSON.utf8)).first)
        let transport = AudioFixtureTransport(pages: audioPages)

        let explore = BookExploreService(transport: transport)
        let kinds = await explore.kinds(for: source)
        let selectTitles = kinds.kinds.filter { $0.type == "select" }.map(\.title)
        #expect(selectTitles == ["线路"])
        let kind = try #require(kinds.kinds.first { $0.navigableURL != nil })
        let outcome = await explore.explore(source: source, kind: kind, page: 1)
        let exploreMessages = outcome.diagnostics.map(\.message)
        let found = try #require(outcome.books.first, "发现页没有书：\(exploreMessages)")
        #expect(found.name == "测试作品")
        #expect(found.author == "社团甲")
        #expect(found.bookURL == "https://asmr.fixture.test/api/workInfo/RJ01707990")
        let foundFlags = Book.typeFlags(fromSourceType: found.type)
        #expect(foundFlags == 32)

        let service = NetworkBookService(transport: transport)
        let detail = await service.loadDetail(searchBook: found, source: source)
        #expect(detail.book.name == "测试作品")
        let intro = detail.book.intro ?? ""
        let introHasDuration = intro.contains("3600")
        #expect(introHasDuration)
        #expect(detail.book.tocUrl == "https://asmr.fixture.test/api/tracks/1707990?v=2")
        let detailFlags = detail.book.typeFlags & 32
        #expect(detailFlags == 32)

        let toc = await service.loadChapters(book: detail.book, source: source)
        let titles = toc.chapters.map(\.title)
        let tocMessages = toc.diagnostics.map(\.message)
        #expect(titles == ["本編/01 开场", "本編/02 正篇"], "\(tocMessages)")
        // 「播放地址||字幕地址」原样保留（iOS 17 起 URL 会把 | 编码掉，正文规则就拆不开了）。
        let firstURL = toc.chapters.first?.url
        #expect(firstURL == "https://media.fixture.test/stream/01.mp3||https://media.fixture.test/01.vtt")

        let first = try #require(toc.chapters.first)
        let readsDirectly = NetworkBookService.readsChapterURLAsMedia(book: detail.book, chapter: first, source: source)
        #expect(readsDirectly)
        let content = await service.loadContent(book: detail.book, chapter: first, source: source)
        #expect(content.content == "https://media.fixture.test/stream/01.mp3")
        #expect(content.supplementalContent == "https://media.fixture.test/01.vtt")
        let second = try #require(toc.chapters.last)
        let media = await service.loadMediaContent(book: detail.book, chapter: second, source: source)
        let stream = try #require(OnlineAudioStream.parse(media.content, defaultHeaders: ["User-Agent": "Fixture"]))
        #expect(stream.url.absoluteString == "https://media.fixture.test/stream/02.mp3")
        #expect(stream.headers["User-Agent"] == "Fixture")
        // 音频文件本身一次也没有被当网页下载。
        let mediaRequests = transport.requests.filter { $0.contains("media.fixture.test") }
        #expect(mediaRequests.isEmpty)
    }

    @Test func mediaURLDetectionAndStreamParsing() throws {
        let plain = NetworkBookService.looksLikeMediaURL("https://a.test/x/01.mp3")
        let query = NetworkBookService.looksLikeMediaURL("https://a.test/x/01.M4A?token=1")
        let attached = NetworkBookService.looksLikeMediaURL("https://a.test/stream?id=1||https://a.test/1.lrc")
        let api = NetworkBookService.looksLikeMediaURL("https://a.test/api/chapter/1")
        let relative = NetworkBookService.looksLikeMediaURL("/relative/01.mp3")
        #expect(plain)
        #expect(query)
        #expect(attached)
        #expect(!api)
        #expect(!relative)

        let withOptions = try #require(OnlineAudioStream.parse(#"https://a.test/01.mp3,{"headers":{"Referer":"https://a.test/"}}"#))
        #expect(withOptions.url.absoluteString == "https://a.test/01.mp3")
        #expect(withOptions.headers["Referer"] == "https://a.test/")
        let withAttachment = try #require(OnlineAudioStream.parse("\nhttps://a.test/01.mp3||https://a.test/01.vtt\n"))
        #expect(withAttachment.attachmentURL?.absoluteString == "https://a.test/01.vtt")
        let html = try #require(OnlineAudioStream.parse(#"<audio src="https://a.test/02.mp3"></audio>"#))
        #expect(html.url.absoluteString == "https://a.test/02.mp3")
        let missing = OnlineAudioStream.parse("没有地址")
        #expect(missing == nil)

        #expect(OnlineAudioStream.isSubtitleOnlyChapter(title: "Track01.wav.vtt", url: "https://m.test/media/download/Track01%EF%BC%9A.wav.vtt||https://m.test/a.vtt"))
        #expect(OnlineAudioStream.isSubtitleOnlyChapter(title: "x", url: "https://m.test/01.LRC?sig=1"))
        #expect(!OnlineAudioStream.isSubtitleOnlyChapter(title: "Track01", url: "https://m.test/stream/Track01.wav||https://m.test/Track01.wav.vtt"))
        #expect(!OnlineAudioStream.isSubtitleOnlyChapter(title: "第1章", url: "https://m.test/api/chapter/1"))
        let mixed = [
            BookChapter(url: "https://m.test/01.mp3||https://m.test/01.vtt", title: "01", bookUrl: "b", index: 0),
            BookChapter(url: "https://m.test/01.mp3.vtt", title: "01.mp3.vtt", bookUrl: "b", index: 1),
            BookChapter(url: "https://m.test/02.mp3", title: "02", bookUrl: "b", index: 2),
        ]
        #expect(OnlineAudioStream.playableChapters(mixed).map(\.index) == [0, 2])
        let onlySubtitles = [BookChapter(url: "https://m.test/01.vtt", title: "01.vtt", bookUrl: "b", index: 0)]
        #expect(OnlineAudioStream.playableChapters(onlySubtitles).count == 1)

        let base = try #require(URL(string: "https://a.test/book/1"))
        let kept = LegadoURLBuilder.resolve("https://m.test/1.mp3||https://m.test/1.vtt", against: base)
        #expect(kept == "https://m.test/1.mp3||https://m.test/1.vtt")
        let resolved = LegadoURLBuilder.resolve("/chapter/2", against: base)
        #expect(resolved == "https://a.test/chapter/2")
    }

    @Test func textSourceStillDownloadsChapterURL() {
        var source = BookSource(bookSourceUrl: "https://text.test", bookSourceName: "文字")
        var content = ContentRule()
        content.content = "@CSS:article@text"
        source.ruleContent = content
        let book = Book(bookUrl: "https://text.test/book", name: "书", origin: source.bookSourceUrl)
        let chapter = BookChapter(url: "https://text.test/files/01.mp3", title: "第一章", bookUrl: book.bookUrl, index: 0)
        let direct = NetworkBookService.readsChapterURLAsMedia(book: book, chapter: chapter, source: source)
        #expect(!direct)
    }

    // MARK: JS 上下文复用

    @Test func javaScriptContextReuseKeepsResultsPerCall() async throws {
        var source = BookSource(bookSourceUrl: "https://reuse.test", bookSourceName: "复用")
        source.jsLib = "function wrap(v) { return '[' + v + ']'; }"
        let evaluator = JavaScriptRuleEvaluator()
        let values = await HTMLDocumentScope.run { () async -> [String] in
            var out: [String] = []
            for index in 0..<3 {
                let value = try? await evaluator.evaluateAsync(
                    script: "wrap(result + '-' + baseUrl)",
                    result: .string("r\(index)"),
                    executionContext: .init(baseURL: "b\(index)", source: source)
                )
                out.append(value?.value.stringValue ?? "nil")
            }
            // 顶层 const / let 的脚本照样能连续执行（这类脚本不复用上下文）。
            for _ in 0..<2 {
                let value = try? await evaluator.evaluateAsync(script: "const x = 2; x * 3", result: .null,
                                                               executionContext: .init(source: source))
                out.append(value?.value.stringValue ?? "nil")
            }
            // java.put 的变量按调用分开返回。
            let first = try? await evaluator.evaluateAsync(script: "java.put('k', result); result", result: .string("v1"),
                                                           executionContext: .init(source: source))
            let second = try? await evaluator.evaluateAsync(script: "java.get('k')", result: .null,
                                                            executionContext: .init(source: source))
            out.append(first?.variables["k"] ?? "nil")
            out.append(second?.value.stringValue ?? "nil")
            return out
        }
        #expect(values == ["[r0-b0]", "[r1-b1]", "[r2-b2]", "6", "6", "v1", ""])
    }

    // MARK: 导入

    @Test func importerUnwrapsOtherAppFormats() throws {
        let importer = BookSourceImporter()
        let wrapped = #"{"code":0,"data":{"list":[{"bookSourceUrl":"https://w.test","bookSourceName":"包装","bookSourceType":"audio"}]}}"#
        let wrappedSources = try importer.decode(Data(wrapped.utf8))
        #expect(wrappedSources.count == 1)
        #expect(wrappedSources.first?.bookSourceType == 1)
        let keyed = #"{"bookSources":[{"bookSourceUrl":"https://k.test","bookSourceName":"键","weight":"3"}]}"#
        let keyedSources = try importer.decode(Data(keyed.utf8))
        #expect(keyedSources.first?.weight == 3)
        let stringEncoded = #""[{\"bookSourceUrl\":\"https://s.test\",\"bookSourceName\":\"转义\"}]""#
        let stringSources = try importer.decode(Data(stringEncoded.utf8))
        #expect(stringSources.first?.bookSourceName == "转义")
        let fenced = "分享给你：\n```json\n[{\"bookSourceUrl\":\"https://f.test\",\"bookSourceName\":\"代码块\",}]\n```\n"
        let fencedSources = try importer.decode(Data(fenced.utf8))
        #expect(fencedSources.first?.bookSourceName == "代码块")
        var bom = Data([0xEF, 0xBB, 0xBF])
        bom.append(Data(#"{"bookSourceUrl":"https://b.test","bookSourceName":"BOM","bookSourceType":32.0}"#.utf8))
        let bomSources = try importer.decode(bom)
        #expect(bomSources.first?.bookSourceType == 1)
        // 注释里的引号、字符串里的 // 不受影响。
        let commented = "[{\"bookSourceUrl\":\"https://c.test/a//b\", /* \"x\": 1, */ \"bookSourceName\":\"注释\", // 尾注\n}]"
        let decoded = try #require(importer.decode(Data(commented.utf8)).first)
        #expect(decoded.bookSourceUrl == "https://c.test/a//b")
        #expect(decoded.bookSourceName == "注释")
    }

    @Test func deepLinksFromOtherApps() throws {
        let legacy = try RuleImportInput.parse("yuedu://booksource/importonline?src=https%3A%2F%2Fa.test%2Fs.json")
        #expect(legacy == .remote(URL(string: "https://a.test/s.json")!, withoutUserAgent: false))
        let auto = try RuleImportInput.parse("legado://import/auto?src=https://a.test/s.json")
        #expect(auto == .remote(URL(string: "https://a.test/s.json")!, withoutUserAgent: false))
        let urlParameter = try RuleImportInput.parse("yuedu://import/bookSource?url=https://a.test/t.json")
        #expect(urlParameter == .remote(URL(string: "https://a.test/t.json")!, withoutUserAgent: false))
        let own = try RuleImportInput.parse("mojuanimport://import/auto?src=https%3A%2F%2Fa.test%2Fm.json")
        #expect(own == .remote(URL(string: "https://a.test/m.json")!, withoutUserAgent: false))
        let inline = #"legado://import/bookSource?src=[{"bookSourceUrl":"https://i.test","bookSourceName":"内联"}]"#
        guard case .json(let json) = try RuleImportInput.parse(inline) else { Issue.record("内联 JSON 没认出来"); return }
        let hasInline = json.contains("内联")
        #expect(hasInline)
        #expect(throws: BookSourceImportError.self) { try RuleImportInput.parse("yuedu://rsssource/importonline?src=https://a.test/r.json") }
        let rssKind = ImportDeepLink.parse("yuedu://rsssource/importonline?src=https://a.test/r.json")?.kind
        #expect(rssKind == "rsssource")
        let notLink = ImportDeepLink.parse("https://a.test/s.json")
        #expect(notLink == nil)
    }

    @Test func sniffsConfigurationFilesFromOtherApps() {
        let book = ImportedConfigurationSniffer.kind(of: Data(audioSourceJSON.utf8))
        #expect(book == .bookSources)
        let rss = ImportedConfigurationSniffer.kind(of: Data(#"[{"sourceUrl":"https://r.test","sourceName":"订阅"}]"#.utf8))
        #expect(rss == .rssSources)
        let replace = ImportedConfigurationSniffer.kind(of: Data(#"[{"name":"净化","pattern":"广告","replacement":""}]"#.utf8))
        #expect(replace == .replaceRules)
        let link = ImportedConfigurationSniffer.kind(of: Data("legado://import/bookSource?src=https://a.test/s.json".utf8))
        #expect(link == .link("legado://import/bookSource?src=https://a.test/s.json"))
        let story = ImportedConfigurationSniffer.kind(of: Data("第一章 开始\n很久很久以前……".utf8))
        #expect(story == nil)
        let novel = String(repeating: "这是一本很长的小说。", count: 2_000)
        let longStory = ImportedConfigurationSniffer.kind(of: Data(novel.utf8))
        #expect(longStory == nil)
    }
}

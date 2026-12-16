import Foundation
import Testing
@testable import LegadoCore

/// 记录每个地址被请求了几次的 mock（并发安全）。
private final class CountingTransport: HTTPTransport, @unchecked Sendable {
    let pages: [String: String]
    let delayNanoseconds: UInt64
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var running = 0
    private var maximumConcurrentValue = 0
    var maximumConcurrent: Int {
        get { lock.lock(); defer { lock.unlock() }; return maximumConcurrentValue }
    }

    init(pages: [String: String], delayNanoseconds: UInt64 = 0) {
        self.pages = pages
        self.delayNanoseconds = delayNanoseconds
    }

    func count(_ url: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[url] ?? 0
    }

    var totalRequests: Int {
        lock.lock(); defer { lock.unlock() }
        return counts.values.reduce(0, +)
    }

    private func begin(_ url: String) {
        lock.lock(); defer { lock.unlock() }
        counts[url, default: 0] += 1
        running += 1
        maximumConcurrentValue = max(maximumConcurrentValue, running)
    }

    private func end() {
        lock.lock(); defer { lock.unlock() }
        running -= 1
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        begin(url.absoluteString)
        if delayNanoseconds > 0 { try? await Task.sleep(nanoseconds: delayNanoseconds) }
        end()
        let body = try #require(pages[url.absoluteString], "缺少 mock 页面：\(url.absoluteString)")
        return .init(data: Data(body.utf8), statusCode: 200, headers: [:], finalURL: url)
    }
}

private actor FirstPageRecorder {
    var calls: [[BookChapter]] = []
    func record(_ chapters: [BookChapter]) { calls.append(chapters) }
}

struct RegexCacheTests {
    @Test func returnsSameCompiledExpressionAndKeepsErrorDescription() throws {
        let cache = RegexCache(capacity: 16)
        let first = try cache.expression(#"\d+"#)
        let second = try cache.expression(#"\d+"#)
        #expect(first === second)
        let insensitive = try cache.expression(#"\d+"#, options: .caseInsensitive)
        #expect(insensitive !== first)

        var direct = ""
        do { _ = try NSRegularExpression(pattern: "(unclosed") } catch { direct = error.localizedDescription }
        var cached = ""
        do { _ = try cache.expression("(unclosed") } catch { cached = error.localizedDescription }
        var cachedAgain = ""
        do { _ = try cache.expression("(unclosed") } catch { cachedAgain = error.localizedDescription }
        #expect(!direct.isEmpty)
        #expect(cached == direct)
        #expect(cachedAgain == direct)
    }

    @Test func staysBoundedAndKeepsRecentlyUsedPatterns() throws {
        let cache = RegexCache(capacity: 16)
        let hot = try cache.expression("hot")
        for index in 0..<200 {
            _ = try cache.expression("p\(index)")
            _ = try cache.expression("hot")
        }
        let count = cache.count
        #expect(count <= 16)
        let again = try cache.expression("hot")
        #expect(again === hot)
    }

    @Test func regexEvaluatorResultsUnchangedWithCache() throws {
        let evaluator = RegexEvaluator()
        let input = "第1章 开始 第22章 继续 第333章 结束"
        let once = try evaluator.captureGroups(pattern: #"第(\d+)章"#, input: input)
        let twice = try evaluator.captureGroups(pattern: #"第(\d+)章"#, input: input)
        #expect(once == twice)
        #expect(once.map { $0[1] } == ["1", "22", "333"])
        let replaced = try evaluator.replacing(pattern: #"\d+"#, in: input, with: "#", firstOnly: false)
        #expect(replaced == "第#章 开始 第#章 继续 第#章 结束")
    }

    @Test func cachedRulePlanEqualsFreshParse() throws {
        let parser = RuleExpressionParser()
        let rules = [
            "@CSS:li a@text", "class.item.0@tag.a@href||id.next@href", "$.data[*].name&&$.data[*].title",
            "//div[@class='x']/text()", "a@text##\\s+##", "@js:result + 1", "tag.p%%tag.span@text"
        ]
        for rule in rules {
            for json in [false, true] {
                let cached = try parser.parse(rule, inputLooksLikeJSON: json)
                let cachedAgain = try parser.parse(rule, inputLooksLikeJSON: json)
                let fresh = try parser.parseUncached(rule, inputLooksLikeJSON: json)
                #expect(cached == fresh)
                #expect(cachedAgain == fresh)
            }
        }
    }
}

struct HTMLDocumentScopeTests {
    private let page = """
        <html><head><script>var secret = 1;</script></head><body>
        <div id="info"><h1>书名甲</h1><span class="author">作者乙</span>
        <p class="intro">简介<b>加粗</b>文字</p><script>var inner = 2;</script></div>
        <ul id="toc">
          <li><a href="/c/1">第一章</a><em>vip</em></li>
          <li><a href="/c/2">第二章</a></li>
          <li><a href="/c/3">第三章</a><em>vip</em></li>
        </ul>
        <table><tr><td class="n">甲</td><td class="v">1</td></tr><tr><td class="n">乙</td><td class="v">2</td></tr></table>
        </body></html>
        """

    private let rules = [
        "@CSS:h1@text", "@CSS:.author@text", "@CSS:.intro@html", "@CSS:.intro@text", "@CSS:#info script@html",
        "@CSS:#info@html", "@XPath://h1/text()", "class.author@text", "@CSS:td.v@text", "tag.h1@text##书名##"
    ]

    private func evaluateAll(_ engine: RuleEngine) async -> [[String]] {
        var results: [[String]] = []
        for rule in rules {
            results.append(await engine.evaluate(rule, inText: page, baseURL: "https://x.test/").strings)
        }
        // 列表 + 行规则（目录的走法）。
        let rows = await engine.evaluate("@CSS:#toc li", inText: page, baseURL: "https://x.test/", listMode: true)
        for item in rows.values {
            var context = RuleExecutionContext(baseURL: "https://x.test/")
            context.isHTMLFragment = true
            for rule in ["@CSS:a@text", "@CSS:a@href", "@CSS:em@text", "@XPath://a/@href", "@CSS:li@html"] {
                results.append(await engine.evaluate(rule, inText: item.stringValue, baseURL: "https://x.test/", context: context).strings)
            }
        }
        let cells = await engine.evaluate("@CSS:tr", inText: page, baseURL: "https://x.test/", listMode: true)
        for item in cells.values {
            var context = RuleExecutionContext(baseURL: "https://x.test/")
            context.isHTMLFragment = true
            results.append(await engine.evaluate("@CSS:td.n@text", inText: item.stringValue, context: context).strings)
        }
        return results
    }

    @Test func scopedParsingProducesIdenticalResults() async {
        let engine = RuleEngine()
        let fresh = await evaluateAll(engine)
        let scope = HTMLDocumentScope()
        let scoped = await HTMLDocumentScope.$current.withValue(scope) {
            await evaluateAll(engine)
        }
        #expect(scoped == fresh)
        // 同一页、同一行的多条规则只解析一次：解析次数明显少于规则数。
        #expect(scope.hitCount > 0)
        #expect(scope.parseCount < 12)
        // `@html` 删除 script 时不能影响缓存里的文档：之后的规则仍能取到 script。
        let scriptAfterHTML = await HTMLDocumentScope.$current.withValue(scope) { () -> [String] in
            _ = await engine.evaluate("@CSS:#info@html", inText: page, baseURL: "https://x.test/")
            return await engine.evaluate("@CSS:#info script@html", inText: page, baseURL: "https://x.test/").strings
        }
        let freshScript = await engine.evaluate("@CSS:#info script@html", inText: page, baseURL: "https://x.test/").strings
        #expect(scriptAfterHTML == freshScript)
        #expect(!freshScript.isEmpty)
    }

    @Test func jsonPagesDecodeOnceAndMatchFreshResults() async {
        let engine = RuleEngine()
        let json = #"{"data":[{"name":"甲","id":1},{"name":"乙","id":2}]}"#
        let freshNames = await engine.evaluate("$.data[*].name", inText: json).strings
        let scopedNames = await HTMLDocumentScope.$current.withValue(HTMLDocumentScope()) {
            await engine.evaluate("$.data[*].name", inText: json).strings
        }
        #expect(freshNames == ["甲", "乙"])
        #expect(scopedNames == freshNames)
        // HTML（以 < 开头）不会被当成 JSON。
        let html = await engine.evaluate("@CSS:b@text", inText: "<p><b>x</b></p>").strings
        #expect(html == ["x"])
    }
}

struct TOCLoadingTests {
    private let base = "https://toc.example.test"

    private func source(next: String? = "@CSS:.pages a@href") -> BookSource {
        var source = BookSource(bookSourceUrl: base, bookSourceName: "并发目录源")
        var toc = TocRule()
        toc.chapterList = "@CSS:li"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        toc.nextTocUrl = next
        source.ruleToc = toc
        var info = BookInfoRule()
        info.name = "@CSS:h1@text"
        source.ruleBookInfo = info
        return source
    }

    /// 第一页列出全部分页（页选式目录），每页 3 章。
    private func pages(count: Int) -> [String: String] {
        let links = (2...count).map { "<a href='/toc/\($0)'>\($0)</a>" }.joined()
        var pages: [String: String] = [:]
        for page in 1...count {
            let items = (1...3).map { "<li><a href='/c/\(page)-\($0)'>第\(page)页第\($0)章</a></li>" }.joined()
            pages[base + "/toc/\(page)"] = "<ul>\(items)</ul><div class='pages'>\(page == 1 ? links : "")</div>"
        }
        return pages
    }

    @Test func concurrentPagesKeepOrderAndMatchSequential() async {
        let transport = CountingTransport(pages: pages(count: 9), delayNanoseconds: 20_000_000)
        let service = NetworkBookService(transport: transport)
        var book = Book(bookUrl: base + "/book", name: "书", origin: base)
        book.tocUrl = base + "/toc/1"
        let sequential = await service.loadChapters(book: book, source: source(), maxPages: 50,
                                                    options: .init(concurrentPages: 1))
        let concurrent = await service.loadChapters(book: book, source: source(), maxPages: 50,
                                                    options: .init(concurrentPages: 4))
        let sequentialTitles = sequential.chapters.map(\.title)
        let concurrentTitles = concurrent.chapters.map(\.title)
        let concurrentURLs = concurrent.chapters.map(\.url)
        let sequentialURLs = sequential.chapters.map(\.url)
        let indexes = concurrent.chapters.map(\.index)
        #expect(sequentialTitles.count == 27)
        #expect(concurrentTitles == sequentialTitles)
        #expect(concurrentURLs == sequentialURLs)
        #expect(indexes == Array(0..<27))
        #expect(concurrent.pagesVisited == sequential.pagesVisited)
        #expect(concurrent.diagnostics.isEmpty)
        #expect(sequentialTitles.first == "第1页第1章")
        #expect(sequentialTitles.last == "第9页第3章")
        let maximum = transport.maximumConcurrent
        #expect(maximum > 1)
        #expect(maximum <= 4)
    }

    @Test func pageLimitStillAppliesWithConcurrentPages() async {
        let transport = CountingTransport(pages: pages(count: 9))
        let service = NetworkBookService(transport: transport)
        var book = Book(bookUrl: base + "/book", name: "书", origin: base)
        book.tocUrl = base + "/toc/1"
        let limited = await service.loadChapters(book: book, source: source(), maxPages: 3, options: .init(concurrentPages: 4))
        let sequential = await service.loadChapters(book: book, source: source(), maxPages: 3, options: .init(concurrentPages: 1))
        let limitedTitles = limited.chapters.map(\.title)
        let sequentialTitles = sequential.chapters.map(\.title)
        #expect(limitedTitles == sequentialTitles)
        #expect(limited.pagesVisited == 3)
        #expect(limited.diagnostics.contains { $0.code == "toc.page_limit" })
    }

    @Test func firstPageCallbackIsPrefixOfFinalList() async {
        let transport = CountingTransport(pages: pages(count: 4))
        let service = NetworkBookService(transport: transport)
        var book = Book(bookUrl: base + "/book", name: "书", origin: base)
        book.tocUrl = base + "/toc/1"
        let recorder = FirstPageRecorder()
        let report = await service.loadChapters(book: book, source: source(), maxPages: 50, options: .init(
            onFirstPage: { chapters in await recorder.record(chapters) }
        ))
        let calls = await recorder.calls
        #expect(calls.count == 1)
        let first = calls.first ?? []
        let firstTitles = first.map(\.title)
        let finalPrefix = Array(report.chapters.prefix(first.count)).map(\.title)
        #expect(firstTitles == ["第1页第1章", "第1页第2章", "第1页第3章"])
        #expect(firstTitles == finalPrefix)
    }

    @Test func singlePageTocDoesNotCallFirstPageCallback() async {
        let transport = CountingTransport(pages: [base + "/toc/1": "<ul><li><a href='/c/1'>一</a></li></ul>"])
        let service = NetworkBookService(transport: transport)
        var book = Book(bookUrl: base + "/book", name: "书", origin: base)
        book.tocUrl = base + "/toc/1"
        let recorder = FirstPageRecorder()
        let report = await service.loadChapters(book: book, source: source(next: nil), maxPages: 50, options: .init(
            onFirstPage: { chapters in await recorder.record(chapters) }
        ))
        let calls = await recorder.calls
        #expect(report.chapters.count == 1)
        #expect(calls.isEmpty)
    }

    @Test func reusesDetailPageWhenTocIsTheDetailPage() async {
        let detailURL = base + "/book/7"
        let html = "<h1>同页书</h1><ul><li><a href='/c/1'>一</a></li><li><a href='/c/2'>二</a></li></ul>"
        let transport = CountingTransport(pages: [detailURL: html])
        let service = NetworkBookService(transport: transport)
        var search = SearchBook(bookURL: detailURL, origin: base, originName: "并发目录源", type: 0, name: "同页书", author: "")
        search.tocURL = ""
        let detail = await service.loadDetail(searchBook: search, source: source(next: nil))
        #expect(detail.book.tocUrl == detailURL)
        #expect(detail.detailPage != nil)
        #expect(transport.count(detailURL) == 1)

        let reused = await service.loadChapters(book: detail.book, source: source(next: nil), maxPages: 50,
                                                options: .init(firstPages: detail.detailPage.map { [$0] } ?? []))
        #expect(transport.count(detailURL) == 1)
        let fresh = await service.loadChapters(book: detail.book, source: source(next: nil), maxPages: 50)
        #expect(transport.count(detailURL) == 2)
        let reusedTitles = reused.chapters.map(\.title)
        let freshTitles = fresh.chapters.map(\.title)
        let reusedURLs = reused.chapters.map(\.url)
        let freshURLs = fresh.chapters.map(\.url)
        #expect(reusedTitles == ["一", "二"])
        #expect(reusedTitles == freshTitles)
        #expect(reusedURLs == freshURLs)
    }

    @Test func templatedDetailURLIsNotReused() async {
        #expect(NetworkBookService.isPlainURL("https://a.test/book/1"))
        #expect(!NetworkBookService.isPlainURL("https://a.test/book/{{key}}"))
        #expect(!NetworkBookService.isPlainURL("https://a.test/book,{\"method\":\"POST\"}"))
        #expect(!NetworkBookService.isPlainURL("/book/1"))
        #expect(!NetworkBookService.isPlainURL("https://a.test/@js:1"))
        #expect(!NetworkBookService.isPlainURL("https://a.test/<js>1</js>"))
    }

    @Test func prefetchedFirstPageIsUsedOnlyWhenURLMatches() async {
        let transport = CountingTransport(pages: pages(count: 2))
        let service = NetworkBookService(transport: transport)
        var book = Book(bookUrl: base + "/book", name: "书", origin: base)
        book.tocUrl = base + "/toc/1"
        let prefetched = await service.prefetchPage(base + "/toc/1", book: book, source: source())
        #expect(prefetched != nil)
        #expect(transport.count(base + "/toc/1") == 1)
        let report = await service.loadChapters(book: book, source: source(), maxPages: 50,
                                                options: .init(firstPages: prefetched.map { [$0] } ?? []))
        #expect(transport.count(base + "/toc/1") == 1)
        #expect(report.chapters.count == 6)
        // 地址不同的预取页不会被误用。
        var other = book
        other.tocUrl = base + "/toc/2"
        let otherReport = await service.loadChapters(book: other, source: source(), maxPages: 50,
                                                     options: .init(firstPages: prefetched.map { [$0] } ?? []))
        let otherFirst = otherReport.chapters.first?.title
        #expect(otherFirst == "第2页第1章")
    }

    @Test func chapterVariablesStillCarryBookVariables() async throws {
        let transport = CountingTransport(pages: [base + "/toc/1": "<ul><li><a href='/c/1'>一</a></li><li><a href='/c/2'>二</a></li></ul>"])
        var book = Book(bookUrl: base + "/book", name: "书", origin: base)
        book.tocUrl = base + "/toc/1"
        book.variable = #"{"bookId":"42"}"#
        let report = await NetworkBookService(transport: transport).loadChapters(book: book, source: source(next: nil))
        #expect(report.chapters.count == 2)
        for chapter in report.chapters {
            let data = Data(try #require(chapter.variable).utf8)
            let variables = try JSONDecoder().decode([String: String].self, from: data)
            #expect(variables["bookId"] == "42")
        }
    }
}

struct JavaScriptReuseTests {
    @Test func reusedVirtualMachineDoesNotLeakGlobals() throws {
        let evaluator = JavaScriptRuleEvaluator()
        for _ in 0..<8 {
            let first = try evaluator.evaluate(script: "var leaked = 'x'; globalThis.other = 'y'; leaked + other",
                                               result: .null, executionContext: .init())
            #expect(first.value.stringValue == "xy")
            let second = try evaluator.evaluate(script: "typeof leaked + ',' + typeof other",
                                                result: .null, executionContext: .init())
            #expect(second.value.stringValue == "undefined,undefined")
        }
    }

    @Test func variablesAndBindingsAreResetPerCall() throws {
        let evaluator = JavaScriptRuleEvaluator()
        let put = try evaluator.evaluate(script: "java.put('k', 'v1'); result",
                                         result: .string("r1"), executionContext: .init(baseURL: "https://a.test/"))
        #expect(put.value.stringValue == "r1")
        #expect(put.variables["k"] == "v1")
        let next = try evaluator.evaluate(script: "String(java.get('k')) + '|' + result + '|' + baseUrl",
                                          result: .string("r2"), executionContext: .init(baseURL: "https://b.test/"))
        #expect(next.value.stringValue.hasSuffix("|r2|https://b.test/"))
        #expect(next.variables["k"] == nil)
        let carried = try evaluator.evaluate(script: "java.get('k')", result: .null,
                                             executionContext: .init(variables: put.variables))
        #expect(carried.value.stringValue == "v1")
    }

    @Test func jsLibStillRunsForEveryCallAndUnboundedCheckStillRejects() throws {
        var source = BookSource(bookSourceUrl: "https://lib.test", bookSourceName: "库")
        source.jsLib = "var counter = 0; function bump() { counter += 1; return counter; }"
        let evaluator = JavaScriptRuleEvaluator()
        for _ in 0..<3 {
            // 每次调用都是新的全局作用域：jsLib 里的计数器不会在调用之间累加。
            let value = try evaluator.evaluate(script: "String(bump())", result: .null, executionContext: .init(source: source))
            #expect(value.value.stringValue == "1")
        }
        for _ in 0..<2 {
            var rejected = false
            do { _ = try evaluator.evaluate(script: "while(true){}", result: .null, executionContext: .init()) }
            catch { rejected = true }
            #expect(rejected)
        }
    }

    @Test func concurrentEvaluationsStayIsolated() async throws {
        let evaluator = JavaScriptRuleEvaluator()
        let results = try await withThrowingTaskGroup(of: (Int, String).self, returning: [Int: String].self) { group in
            for index in 0..<16 {
                group.addTask {
                    let value = try await evaluator.evaluateAsync(
                        script: "var n = \(index); java.put('n', String(n)); String(n * 2)",
                        result: .null, executionContext: .init())
                    return (index, value.value.stringValue + "/" + (value.variables["n"] ?? ""))
                }
            }
            var collected: [Int: String] = [:]
            for try await (index, value) in group { collected[index] = value }
            return collected
        }
        for index in 0..<16 {
            #expect(results[index] == "\(index * 2)/\(index)")
        }
    }
}

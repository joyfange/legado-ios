import Foundation

public struct BookDetailReport: Sendable {
    public var book: Book
    public var diagnostics: [RuleDiagnostic]
    /// 详情页的原始响应（只在内存中传递，不进缓存）。目录地址就是详情页时，
    /// 目录直接复用这份响应，不再把同一页请求第二遍。
    public var detailPage: PrefetchedPage?

    public init(book: Book, diagnostics: [RuleDiagnostic] = [], detailPage: PrefetchedPage? = nil) {
        self.book = book
        self.diagnostics = diagnostics
        self.detailPage = detailPage
    }
}

/// 已经取回的一页（详情页，或与详情并行预取的目录第一页）。
public struct PrefetchedPage: Sendable {
    public var requestURL: String
    public var response: HTTPResponse

    public init(requestURL: String, response: HTTPResponse) {
        self.requestURL = requestURL
        self.response = response
    }

    func matches(_ url: String) -> Bool {
        url == requestURL || url == response.finalURL.absoluteString
    }
}

/// 目录加载的可选项：可复用的已取回页面、第一页解析完的回调、分页并发宽度。
public struct ChapterListLoadOptions: Sendable {
    public var firstPages: [PrefetchedPage]
    /// 目录有多页时，第一页解析完立即回调（章节已去重、编号；倒序目录不回调）。
    /// 回调里的章节是最终目录的前缀，最终结果仍以返回值为准。
    public var onFirstPage: (@Sendable ([BookChapter]) async -> Void)?
    /// 已知的多个分页地址同时请求的数量上限（只并发网络请求，解析仍按顺序进行）。
    public var concurrentPages: Int

    public init(
        firstPages: [PrefetchedPage] = [],
        onFirstPage: (@Sendable ([BookChapter]) async -> Void)? = nil,
        concurrentPages: Int = 4
    ) {
        self.firstPages = firstPages
        self.onFirstPage = onFirstPage
        self.concurrentPages = concurrentPages
    }
}

public struct ChapterListReport: Sendable {
    public var chapters: [BookChapter]
    public var diagnostics: [RuleDiagnostic]
    public var pagesVisited: Int

    public init(chapters: [BookChapter], diagnostics: [RuleDiagnostic] = [], pagesVisited: Int = 0) {
        self.chapters = chapters
        self.diagnostics = diagnostics
        self.pagesVisited = pagesVisited
    }
}

public struct ChapterContentReport: Sendable {
    public var title: String?
    public var content: String
    public var supplementalContent: String?
    public var diagnostics: [RuleDiagnostic]
    public var pagesVisited: Int

    public init(
        title: String? = nil,
        content: String = "",
        supplementalContent: String? = nil,
        diagnostics: [RuleDiagnostic] = [],
        pagesVisited: Int = 0
    ) {
        self.title = title
        self.content = content
        self.supplementalContent = supplementalContent
        self.diagnostics = diagnostics
        self.pagesVisited = pagesVisited
    }
}

public struct NetworkBookService: Sendable {
    private let transport: any HTTPTransport
    private let urlBuilder: LegadoURLBuilder
    private let engine: RuleEngine
    private let networkPolicy: SourceNetworkPolicy
    private let webViewExecutor: (any SourceWebViewRequestExecuting)?
    private let snapshotRecorder: (any DifferentialSnapshotRecording)?

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport.shared,
        urlBuilder: LegadoURLBuilder = .init(),
        engine: RuleEngine = .init(),
        networkPolicy: SourceNetworkPolicy = .shared,
        webViewExecutor: (any SourceWebViewRequestExecuting)? = nil,
        snapshotRecorder: (any DifferentialSnapshotRecording)? = nil
    ) {
        self.transport = transport
        self.urlBuilder = urlBuilder
        self.engine = engine
        self.networkPolicy = networkPolicy
        self.webViewExecutor = webViewExecutor
        self.snapshotRecorder = snapshotRecorder
    }

    public func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        let started = LoadTiming.now()
        let report = await HTMLDocumentScope.run {
            await loadDetailInScope(searchBook: searchBook, source: source)
        }
        LoadTiming.log("详情", source: source.bookSourceName, since: started,
                       detail: report.diagnostics.isEmpty ? "" : "\(report.diagnostics.count) 条诊断")
        return report
    }

    private func loadDetailInScope(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        var book = Book(
            bookUrl: searchBook.bookURL,
            name: searchBook.name,
            author: searchBook.author,
            origin: source.bookSourceUrl
        )
        book.originName = source.bookSourceName
        book.type = Book.typeFlags(fromSourceType: searchBook.type)
        book.kind = searchBook.kind
        book.coverUrl = searchBook.coverURL
        book.intro = MetadataTextSanitizer().clean(searchBook.intro)
        book.wordCount = searchBook.wordCount
        book.latestChapterTitle = searchBook.latestChapterTitle
        book.tocUrl = searchBook.tocURL
        book.originOrder = searchBook.originOrder
        book.variable = encodeVariables(searchBook.variables)

        guard let rules = source.ruleBookInfo else {
            return .init(book: book, diagnostics: [diagnostic(
                code: "detail.configuration",
                message: "书源缺少详情规则",
                rule: searchBook.bookURL
            )])
        }

        do {
            let response = try await request(
                searchBook.bookURL,
                source: source,
                stage: .detail,
                context: .init(variables: searchBook.variables, source: source, book: book)
            )
            var document = PageDocument(response: response)
            var diagnostics: [RuleDiagnostic] = []
            var execution = RuleExecutionContext(
                variables: searchBook.variables.merging(response.requestVariables) { _, requestValue in requestValue },
                baseURL: response.finalURL.absoluteString,
                source: source,
                book: book
            )
            if let initialRule = rules.`init`, !initialRule.isEmpty {
                let initial = await evaluate(initialRule, in: document, listMode: true, context: execution)
                diagnostics += initial.diagnostics
                execution.variables = initial.variables
                if let first = initial.values.first {
                    document = .init(value: first, baseURL: document.baseURL, isFragment: true)
                }
            }

            let name = await evaluate(rules.name, in: document, context: execution)
            execution.variables = name.variables
            let author = await evaluate(rules.author, in: document, context: execution)
            execution.variables = author.variables
            let kind = await evaluate(rules.kind, in: document, context: execution)
            execution.variables = kind.variables
            let intro = await evaluate(rules.intro, in: document, context: execution)
            execution.variables = intro.variables
            let lastChapter = await evaluate(rules.lastChapter, in: document, context: execution)
            execution.variables = lastChapter.variables
            let cover = await evaluate(rules.coverUrl, in: document, context: execution)
            execution.variables = cover.variables
            let toc = await evaluate(rules.tocUrl, in: document, context: execution)
            execution.variables = toc.variables
            let wordCount = await evaluate(rules.wordCount, in: document, context: execution)
            execution.variables = wordCount.variables
            let evaluations = [name, author, kind, intro, lastChapter, cover, toc, wordCount]
            diagnostics += evaluations.flatMap(\.diagnostics)

            book.name = nonempty(name.joinedString) ?? book.name
            book.author = nonempty(author.joinedString) ?? book.author
            book.kind = nonempty(kind.strings.filter { !$0.isEmpty }.joined(separator: ",")) ?? book.kind
            book.intro = MetadataTextSanitizer().clean(intro.joinedString) ?? book.intro
            book.latestChapterTitle = nonempty(lastChapter.joinedString) ?? book.latestChapterTitle
            book.wordCount = nonempty(wordCount.joinedString) ?? book.wordCount
            if let value = nonempty(cover.joinedString) {
                book.coverUrl = resolve(value, against: response.finalURL)
                CoverRequestRegistry.shared.register(cover: book.coverUrl, source: source)
            }
            let tocValue = document.isHTML ? toc.leadingString : toc.joinedString
            book.tocUrl = nonempty(tocValue).map { resolve($0, against: response.finalURL) }
                ?? nonempty(book.tocUrl)
                ?? response.finalURL.absoluteString
            book.variable = encodeVariables(execution.variables)
            let reusable = snapshotRecorder == nil && Self.isPlainURL(searchBook.bookURL)
                ? PrefetchedPage(requestURL: searchBook.bookURL, response: response)
                : nil
            return .init(book: book, diagnostics: diagnostics, detailPage: reusable)
        } catch {
            return .init(book: book, diagnostics: [diagnostic(error, stage: "detail", rule: searchBook.bookURL)])
        }
    }

    public func loadChapters(
        book: Book,
        source: BookSource,
        maxPages: Int = 20
    ) async -> ChapterListReport {
        await loadChapters(book: book, source: source, maxPages: maxPages, options: .init())
    }

    public func loadChapters(
        book: Book,
        source: BookSource,
        maxPages: Int,
        options: ChapterListLoadOptions
    ) async -> ChapterListReport {
        let started = LoadTiming.now()
        let report = await HTMLDocumentScope.run {
            await loadChaptersInScope(book: book, source: source, maxPages: maxPages, options: options)
        }
        LoadTiming.log("目录", source: source.bookSourceName, since: started,
                       detail: "\(report.chapters.count) 章 / \(report.pagesVisited) 页")
        return report
    }

    /// 与详情并行预取目录第一页（只对不含模板 / JS / 请求选项的普通网址）。失败返回 nil，
    /// 之后目录加载会照常重新请求。
    public func prefetchPage(_ url: String, book: Book, source: BookSource) async -> PrefetchedPage? {
        guard snapshotRecorder == nil, Self.isPlainURL(url) else { return nil }
        guard let response = try? await request(
            url,
            source: source,
            stage: .toc,
            baseURL: URL(string: book.bookUrl),
            context: .init(variables: decodeVariables(book.variable), source: source, book: book)
        ) else { return nil }
        return .init(requestURL: url, response: response)
    }

    /// 普通的绝对网址：不含 `{{ }}` 模板、JS、`@get`、`<1,2>` 页码模板和 `,{...}` 请求选项。
    /// 这类请求与当时的变量无关，可以提前或并发发出，结果与按顺序请求相同。
    static func isPlainURL(_ value: String) -> Bool {
        let lower = value.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        if value.contains("{{") || value.contains("<") || value.contains("@get") || lower.contains("js:") || lower.contains("<js") {
            return false
        }
        return value.range(of: #",\s*\{"#, options: .regularExpression) == nil
    }

    private func loadChaptersInScope(
        book: Book,
        source: BookSource,
        maxPages: Int,
        options: ChapterListLoadOptions
    ) async -> ChapterListReport {
        guard let rules = source.ruleToc,
              var listRule = nonempty(rules.chapterList) else {
            return .init(chapters: [], diagnostics: [diagnostic(
                code: "toc.configuration",
                message: "书源缺少目录列表规则",
                rule: book.tocUrl
            )])
        }
        let reverse = listRule.hasPrefix("-")
        if listRule.hasPrefix("-") || listRule.hasPrefix("+") { listRule.removeFirst() }
        let firstURL = nonempty(book.tocUrl) ?? book.bookUrl
        var queue = [firstURL]
        var visited = Set<String>()
        var requested = Set<String>()
        var chapters: [BookChapter] = []
        var diagnostics: [RuleDiagnostic] = []
        var sharedContext = RuleExecutionContext(
            variables: decodeVariables(book.variable),
            source: source,
            book: book
        )
        let pageLimit = max(maxPages, 1)
        // 已取回的页面：详情页 / 预取的第一页（只用于第一个请求）。
        var reusable = options.firstPages
        // 并发预取回来、尚未解析的分页。
        var prefetched: [String: Result<HTTPResponse, Error>] = [:]
        var firstPageReported = false
        // 大目录里绝大多数章节的变量表与上一章相同：相同就复用同一份编码结果（字符串共享存储）。
        var lastVariables: [String: String]?
        var lastEncoded: String?

        while let pageURL = queue.first, visited.count < pageLimit {
            queue.removeFirst()
            guard requested.insert(pageURL).inserted else { continue }
            do {
                let response: HTTPResponse
                if visited.isEmpty, let index = reusable.firstIndex(where: { $0.matches(pageURL) }) {
                    response = reusable[index].response
                    reusable.removeAll()
                } else if let stored = prefetched.removeValue(forKey: pageURL) {
                    response = try stored.get()
                } else {
                    let requestContext = URLTemplateContext(variables: sharedContext.variables, source: source, book: book)
                    let width = min(max(options.concurrentPages, 1), 8)
                    var batch: [String] = []
                    if width > 1, Self.isPlainURL(pageURL) {
                        for candidate in queue where batch.count < width - 1 {
                            guard visited.count + 1 + batch.count < pageLimit else { break }
                            if Self.isPlainURL(candidate), !requested.contains(candidate),
                               prefetched[candidate] == nil, !batch.contains(candidate) {
                                batch.append(candidate)
                            }
                        }
                    }
                    if batch.isEmpty {
                        response = try await request(
                            pageURL,
                            source: source,
                            stage: .toc,
                            baseURL: URL(string: book.bookUrl),
                            context: requestContext
                        )
                    } else {
                        let fetched = await fetchConcurrently([pageURL] + batch, source: source, book: book, context: requestContext)
                        for (url, result) in fetched where url != pageURL { prefetched[url] = result }
                        guard let own = fetched[pageURL] else { throw CancellationError() }
                        response = try own.get()
                    }
                }
                let canonicalURL = response.finalURL.absoluteString
                guard visited.insert(pageIdentity(pageURL, finalURL: canonicalURL)).inserted else { continue }
                let document = PageDocument(response: response)
                var pageContext = sharedContext
                pageContext.variables.merge(response.requestVariables) { _, requestValue in requestValue }
                pageContext.baseURL = document.baseURL
                let list = await evaluate(listRule, in: document, listMode: true, context: pageContext)
                diagnostics += list.diagnostics
                pageContext.variables = list.variables
                for item in list.listItems(rule: listRule) {
                    try Task.checkCancellation()
                    let fragment = PageDocument(value: item, baseURL: document.baseURL, isFragment: true)
                    var itemContext = pageContext
                    let name = await evaluate(rules.chapterName, in: fragment, context: itemContext)
                    itemContext.variables = name.variables
                    let url = await evaluate(rules.chapterUrl, in: fragment, context: itemContext)
                    itemContext.variables = url.variables
                    let volume = await evaluate(rules.isVolume, in: fragment, context: itemContext)
                    itemContext.variables = volume.variables
                    let vip = await evaluate(rules.isVip, in: fragment, context: itemContext)
                    itemContext.variables = vip.variables
                    let pay = await evaluate(rules.isPay, in: fragment, context: itemContext)
                    itemContext.variables = pay.variables
                    let info = await evaluate(rules.updateTime, in: fragment, context: itemContext)
                    itemContext.variables = info.variables
                    diagnostics += [name, url, volume, vip, pay, info].flatMap(\.diagnostics)
                    guard let title = nonempty(name.joinedString) else { continue }
                    let isVolume = truthy(volume.joinedString)
                    let rawURL = nonempty(fragment.isHTML ? url.leadingString : url.joinedString)
                        ?? (isVolume ? "#volume-\(chapters.count)" : canonicalURL)
                    var chapter = BookChapter(
                        url: resolve(rawURL, against: response.finalURL),
                        title: title,
                        bookUrl: book.bookUrl,
                        index: chapters.count
                    )
                    chapter.baseUrl = canonicalURL
                    chapter.isVolume = isVolume
                    chapter.isVip = truthy(vip.joinedString)
                    chapter.isPay = truthy(pay.joinedString)
                    chapter.tag = nonempty(info.joinedString)
                    if let lastVariables, lastVariables == itemContext.variables {
                        chapter.variable = lastEncoded
                    } else {
                        let encoded = encodeVariables(itemContext.variables)
                        lastVariables = itemContext.variables
                        lastEncoded = encoded
                        chapter.variable = encoded
                    }
                    chapters.append(chapter)
                }
                let next = await evaluate(rules.nextTocUrl, in: document, context: pageContext)
                diagnostics += next.diagnostics
                sharedContext.variables = next.variables
                for value in next.strings where !value.isEmpty {
                    let absolute = resolve(value, against: response.finalURL)
                    if !requested.contains(absolute), !queue.contains(absolute) { queue.append(absolute) }
                }
                if !firstPageReported, let onFirstPage = options.onFirstPage {
                    firstPageReported = true
                    if !reverse, !queue.isEmpty, visited.count < pageLimit, !chapters.isEmpty {
                        await onFirstPage(Self.numberedUnique(chapters))
                    }
                }
            } catch is CancellationError {
                diagnostics.append(diagnostic(code: "toc.cancelled", message: "目录加载已取消", rule: pageURL))
                break
            } catch {
                diagnostics.append(diagnostic(error, stage: "toc", rule: pageURL))
            }
        }

        if !queue.isEmpty, visited.count >= pageLimit {
            diagnostics.append(diagnostic(code: "toc.page_limit", message: "目录超过分页上限，未能完整加载，请调整书源分页规则。", rule: firstURL))
        }
        if reverse { chapters.reverse() }
        chapters = Self.numberedUnique(chapters)
        if chapters.isEmpty {
            diagnostics.append(diagnostic(code: "toc.empty", message: "目录规则未解析到章节", rule: listRule))
        }
        return .init(chapters: chapters, diagnostics: diagnostics, pagesVisited: visited.count)
    }

    /// 按地址去重（保留第一次出现）并重新编号。
    static func numberedUnique(_ chapters: [BookChapter]) -> [BookChapter] {
        var unique = Set<String>()
        var result = chapters.filter { unique.insert($0.url).inserted }
        for index in result.indices { result[index].index = index }
        return result
    }

    /// 同时请求几页目录（只做网络请求，不解析），按网址返回结果。
    private func fetchConcurrently(
        _ urls: [String],
        source: BookSource,
        book: Book,
        context: URLTemplateContext
    ) async -> [String: Result<HTTPResponse, Error>] {
        let baseURL = URL(string: book.bookUrl)
        return await withTaskGroup(of: (String, Result<HTTPResponse, Error>).self,
                                   returning: [String: Result<HTTPResponse, Error>].self) { group in
            for url in urls {
                group.addTask {
                    // 子任务会继承 TaskLocal；网络请求不应碰到父任务的解析缓存。
                    await HTMLDocumentScope.$current.withValue(nil) { () async -> (String, Result<HTTPResponse, Error>) in
                        do {
                            let response = try await request(url, source: source, stage: .toc, baseURL: baseURL, context: context)
                            return (url, .success(response))
                        } catch {
                            return (url, .failure(error))
                        }
                    }
                }
            }
            var results: [String: Result<HTTPResponse, Error>] = [:]
            for await (url, result) in group { results[url] = result }
            return results
        }
    }

    public func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String? = nil,
        maxPages: Int = 20
    ) async -> ChapterContentReport {
        let started = LoadTiming.now()
        let report = await HTMLDocumentScope.run {
            await loadContentInScope(book: book, chapter: chapter, source: source,
                                     nextChapterURL: nextChapterURL, maxPages: maxPages)
        }
        LoadTiming.log("正文", source: source.bookSourceName, since: started,
                       detail: "\(chapter.title) · \(report.content.count) 字 / \(report.pagesVisited) 页")
        return report
    }

    private func loadContentInScope(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int
    ) async -> ChapterContentReport {
        guard let rules = source.ruleContent,
              let contentRule = nonempty(rules.content) else {
            return .init(diagnostics: [diagnostic(
                code: "content.configuration",
                message: "书源缺少正文规则",
                rule: chapter.url
            )])
        }
        var queue = [chapter.url]
        var visited = Set<String>()
        var requested = Set<String>()
        var contents: [String] = []
        var supplemental: String?
        var title: String?
        var diagnostics: [RuleDiagnostic] = []
        var contentVariables = decodeVariables(book.variable)
        contentVariables.merge(decodeVariables(chapter.variable)) { _, chapterValue in chapterValue }
        let stopURL = nextChapterURL.map { value in
            URL(string: chapter.baseUrl).map { resolve(value, against: $0) } ?? value
        }

        while let pageURL = queue.first, visited.count < max(maxPages, 1) {
            queue.removeFirst()
            guard pageURL != stopURL, requested.insert(pageURL).inserted else { continue }
            do {
                let response = try await request(
                    pageURL,
                    source: source,
                    stage: .content,
                    baseURL: URL(string: chapter.baseUrl),
                    context: .init(
                        variables: contentVariables,
                        source: source,
                        book: book,
                        chapter: chapter
                    )
                )
                let canonicalURL = response.finalURL.absoluteString
                guard canonicalURL != stopURL,
                      visited.insert(pageIdentity(pageURL, finalURL: canonicalURL)).inserted else { continue }
                let document = PageDocument(response: response)
                var execution = RuleExecutionContext(
                    variables: contentVariables.merging(response.requestVariables) { _, requestValue in requestValue },
                    baseURL: canonicalURL,
                    source: source,
                    book: book,
                    chapter: chapter
                )
                let content = await evaluate(contentRule, in: document, context: execution)
                diagnostics += content.diagnostics
                execution.variables = content.variables
                contentVariables = execution.variables
                var pageContent = content.strings.filter { !$0.isEmpty }.joined(separator: "\n")
                if source.bookSourceType == 0 {
                    pageContent = ChapterHTMLFormatter().format(pageContent, baseURL: response.finalURL)
                }
                if !pageContent.isEmpty { contents.append(pageContent) }
                if title == nil {
                    let value = await evaluate(rules.title, in: document, context: execution)
                    diagnostics += value.diagnostics
                    execution.variables = value.variables
                    contentVariables = execution.variables
                    title = nonempty(value.joinedString)
                }
                if supplemental == nil {
                    let value = await evaluate(rules.subContent, in: document, context: execution)
                    diagnostics += value.diagnostics
                    execution.variables = value.variables
                    contentVariables = execution.variables
                    supplemental = nonempty(value.strings.filter { !$0.isEmpty }.joined(separator: "\n"))
                }
                let next = await evaluate(rules.nextContentUrl, in: document, context: execution)
                diagnostics += next.diagnostics
                contentVariables = next.variables
                for value in next.strings where !value.isEmpty {
                    let absolute = resolve(value, against: response.finalURL)
                    if absolute != stopURL, !requested.contains(absolute), !queue.contains(absolute) {
                        queue.append(absolute)
                    }
                }
            } catch is CancellationError {
                diagnostics.append(diagnostic(code: "content.cancelled", message: "正文加载已取消", rule: pageURL))
                break
            } catch {
                diagnostics.append(diagnostic(error, stage: "content", rule: pageURL))
            }
        }

        if !queue.isEmpty, visited.count >= max(maxPages, 1) {
            diagnostics.append(diagnostic(code: "content.page_limit", message: "正文超过分页上限，未能完整加载，请调整书源分页规则。", rule: chapter.url))
        }
        var content = contents.joined(separator: "\n")
        if let replacement = nonempty(rules.replaceRegex) {
            let replaced = await engine.evaluate(
                replacement, inText: content,
                context: .init(variables: contentVariables, baseURL: chapter.baseUrl, source: source, book: book, chapter: chapter)
            )
            diagnostics += replaced.diagnostics
            if !replaced.diagnostics.contains(where: { $0.severity == .error }) {
                content = replaced.strings.joined(separator: "\n")
            }
        }
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !chapter.isVolume {
            // 书源自己报的原因（如「短剧播放地址获取失败：上游返回非 JSON」）一并显示，方便判断是书源服务器的问题。
            let reason = (contentVariables[JavaScriptRuleEvaluator.toastKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            diagnostics.append(diagnostic(code: "content.empty",
                                          message: reason.isEmpty ? "正文规则未解析到内容" : "正文规则未解析到内容：\(reason)",
                                          rule: contentRule))
        }
        return .init(
            title: title,
            content: content,
            supplementalContent: supplemental,
            diagnostics: diagnostics,
            pagesVisited: visited.count
        )
    }

    private func request(
        _ value: String,
        source: BookSource,
        stage: DifferentialStage,
        baseURL: URL? = nil,
        context: URLTemplateContext? = nil
    ) async throws -> HTTPResponse {
        // 书源 header 与 URL 模板里的 `{{ }}` 可能执行同步 JS（含 java.ajax 的信号量等待），
        // 放到 GCD 线程上执行，不占用 Swift 协作线程池（和搜索一致）。
        let urlBuilder = self.urlBuilder
        let templateContext = context ?? .init(source: source)
        let resolvedBase = baseURL ?? URL(string: source.bookSourceUrl)
        let prepared = try await RuleExecutionWorker.run {
            try urlBuilder.prepare(
                value,
                context: templateContext,
                baseURL: resolvedBase,
                defaultHeaders: try BookSourceHeaderResolver().resolve(source)
            )
        }
        let timeout = min(max(Double(source.respondTime) / 1_000, 15), 180)
        return try await networkPolicy.execute(
            prepared,
            source: source,
            transport: transport,
            timeout: timeout,
            webViewExecutor: webViewExecutor,
            snapshotRecorder: snapshotRecorder,
            snapshotStage: stage
        )
    }

    private func evaluate(
        _ rule: String?,
        in document: PageDocument,
        listMode: Bool = false,
        context: RuleExecutionContext = .init()
    ) async -> RuleEvaluation {
        guard let rule = nonempty(rule) else { return .init(variables: context.variables) }
        var context = context
        context.isHTMLFragment = document.isFragment
        if document.isHTML {
            return await engine.evaluate(
                rule,
                inText: document.value.stringValue,
                baseURL: document.baseURL,
                listMode: listMode,
                context: context
            )
        }
        // Android Legado hands a leading <js>/@js: the raw response text as
        // `result`, even when the page is JSON.
        if let raw = document.rawText, rule.startsWithJavaScriptRule {
            return await engine.evaluate(rule, in: .string(raw), listMode: listMode, context: context)
        }
        return await engine.evaluate(rule, in: document.value, listMode: listMode, context: context)
    }

    private func resolve(_ value: String, against baseURL: URL) -> String {
        LegadoURLBuilder.resolve(value, against: baseURL)
    }

    private func pageIdentity(_ request: String, finalURL: String) -> String {
        guard let range = request.range(of: #",\s*(?=\{)"#, options: .regularExpression) else { return finalURL }
        return finalURL + request[range.lowerBound...]
    }

    private func truthy(_ value: String?) -> Bool {
        guard let value else { return false }
        return ["true", "1", "yes", "是", "vip", "paid"].contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private func encodeVariables(_ variables: [String: String]) -> String? {
        guard !variables.isEmpty,
              let data = try? JSONEncoder().encode(variables) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func decodeVariables(_ source: String?) -> [String: String] {
        guard let source, let data = source.data(using: .utf8),
              let variables = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return variables
    }

    private func nonempty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private func diagnostic(_ error: Error, stage: String, rule: String) -> RuleDiagnostic {
        if let error = error as? RuleEngineError { return error.diagnostic }
        return diagnostic(code: "\(stage).request", message: error.localizedDescription, rule: rule)
    }

    private func diagnostic(code: String, message: String, rule: String) -> RuleDiagnostic {
        .init(severity: .error, code: code, message: message, rule: rule)
    }

    private struct PageDocument: Sendable {
        var value: JSONValue
        var isHTML: Bool
        var baseURL: String
        var isFragment = false
        var rawText: String?

        init(response: HTTPResponse) {
            // 只解码一次正文（decodedJSON 内部会再解码一遍 decodedText）。
            let text = response.decodedText
            if let json = try? JSONValue.decode(data: Data(text.utf8)) {
                value = json
                isHTML = false
                rawText = text
            } else {
                value = .string(text)
                isHTML = true
            }
            baseURL = response.finalURL.absoluteString
        }

        init(value: JSONValue, baseURL: String, isFragment: Bool = false) {
            self.value = value
            if case .string = value { self.isHTML = true }
            else { self.isHTML = false }
            self.baseURL = baseURL
            self.isFragment = isFragment
        }
    }
}

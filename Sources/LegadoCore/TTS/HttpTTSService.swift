import Foundation
import CryptoKit

public enum HttpTTSServiceError: Error, LocalizedError, Sendable {
    case emptyText
    case invalidContentType(expected: String, actual: String, body: String)
    case textResponse(contentType: String, body: String)
    case missingLoginFields(engine: String, fields: [String])

    public var errorDescription: String? {
        switch self {
        case .emptyText:
            "朗读文本为空"
        case .invalidContentType(let expected, let actual, let body):
            "TTS 返回类型不匹配（期望 \(expected)，实际 \(actual)）：\(body)"
        case .textResponse(_, let body):
            body
        case .missingLoginFields(let engine, let fields):
            "「\(engine)」需要先在朗读源的「登录 / 配置」里填写 \(fields.joined(separator: "、"))，填好后再试听。"
        }
    }
}

public struct HttpTTSAudio: Sendable {
    public var data: Data
    public var contentType: String?
    public var finalURL: URL

    public init(data: Data, contentType: String?, finalURL: URL) {
        self.data = data
        self.contentType = contentType
        self.finalURL = finalURL
    }
}

public struct HttpTTSAudioStream: Sendable {
    public var contentType: String?
    public var finalURL: URL
    public var expectedContentLength: Int64?
    public var chunks: AsyncThrowingStream<Data, Error>
    public var isIncremental: Bool

    public init(
        contentType: String?,
        finalURL: URL,
        expectedContentLength: Int64?,
        chunks: AsyncThrowingStream<Data, Error>,
        isIncremental: Bool
    ) {
        self.contentType = contentType
        self.finalURL = finalURL
        self.expectedContentLength = expectedContentLength
        self.chunks = chunks
        self.isIncremental = isIncremental
    }
}

public actor HttpTTSAudioCache {
    public static let shared = HttpTTSAudioCache()
    private let directory: URL
    private let maximumBytes: Int64

    public init(directory: URL? = nil, maximumBytes: Int64 = 128 * 1_024 * 1_024) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/httpTTS_cache", isDirectory: true)
        self.maximumBytes = maximumBytes
    }

    public func data(for key: String) -> Data? {
        let url = directory.appendingPathComponent(key + ".audio")
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    public func store(_ data: Data, for key: String) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(key + ".audio"), options: .atomic)
            trimIfNeeded()
        } catch { }
    }

    public func clear() { try? FileManager.default.removeItem(at: directory) }

    /// 当前缓存占用的字节数（朗读管理页「TTS 缓存」显示用）。
    public func totalBytes() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return files.reduce(Int64(0)) { total, url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { return total }
            return total + Int64(values?.fileSize ?? 0)
        }
    }

    private func trimIfNeeded() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }
        var entries: [(URL, Int64, Date)] = files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            return (url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        guard total > maximumBytes else { return }
        entries.sort { $0.2 < $1.2 }
        for entry in entries where total > maximumBytes {
            try? FileManager.default.removeItem(at: entry.0)
            total -= entry.1
        }
    }
}

public actor HttpTTSService {
    private let urlBuilder: LegadoURLBuilder
    private let networkPolicy: SourceNetworkPolicy
    private let transport: any HTTPTransport
    private let cache: HttpTTSAudioCache

    public init(
        urlBuilder: LegadoURLBuilder = .init(),
        networkPolicy: SourceNetworkPolicy = .shared,
        transport: any HTTPTransport = URLSessionHTTPTransport.shared,
        cache: HttpTTSAudioCache = .shared
    ) {
        self.urlBuilder = urlBuilder
        self.networkPolicy = networkPolicy
        self.transport = transport
        self.cache = cache
    }

    public func audio(engine: HttpTTS, text: String, speechRate: Int) async throws -> HttpTTSAudio {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw HttpTTSServiceError.emptyText }
        try Self.requireLoginFields(engine)
        let source = engine.bookSourceAdapter
        let cacheKey = try Self.cacheKey(engine: engine, text: text, speechRate: speechRate)
        let context = URLTemplateContext(
            key: text,
            variables: [
                "speakText": text,
                "speakSpeed": String(speechRate)
            ],
            source: source
        )
        // Next 引擎一类的「微软发言人转发服务器」（…/tts?t=文字&v=zh-CN-…Neural）大多已失效或改成返回自己的广告音频，
        // 读一段就卡住、一直播放无关内容。识别出这类网址时直接连内置的微软 Edge 朗读（同一个发言人和语速），
        // 并且不用旧缓存（旧缓存里可能存的就是广告音频）。
        if let edgeURL = edgeForwardURL(engine: engine, text: text, speechRate: speechRate) {
            let edgeKey = cacheKey + "#edge"
            if let data = await cache.data(for: edgeKey) {
                return .init(data: data, contentType: "audio/mpeg", finalURL: edgeURL)
            }
            let data = try await EdgeTTSClient.synthesize(text: text, options: .init(url: edgeURL))
            await cache.store(data, for: edgeKey)
            return .init(data: data, contentType: "audio/mpeg", finalURL: edgeURL)
        }
        if let data = await cache.data(for: cacheKey) {
            return .init(data: data, contentType: engine.contentType, finalURL: cacheURL(engine: engine))
        }
        var lastError: Error = HttpTTSServiceError.emptyText
        for attempt in 0..<6 {
            try Task.checkCancellation()
            do {
                let prepared = try urlBuilder.prepare(
                    engine.url,
                    context: context,
                    defaultHeaders: try BookSourceHeaderResolver().resolve(source)
                )
                if EdgeTTSClient.isEdgeURL(prepared.url) {
                    // 内置微软 Edge 朗读：不经过第三方转发服务器。
                    let data = try await EdgeTTSClient.synthesize(text: text, options: .init(url: prepared.url))
                    await cache.store(data, for: cacheKey)
                    return .init(data: data, contentType: "audio/mpeg", finalURL: prepared.url)
                }
                var response = try await networkPolicy.execute(
                    prepared,
                    source: source,
                    transport: transport,
                    timeout: 300
                )
                if try evaluateLoginCheckIfNeeded(engine: engine, source: source, response: response) {
                    let rebuilt = try urlBuilder.prepare(
                        engine.url,
                        context: context,
                        defaultHeaders: try BookSourceHeaderResolver().resolve(source)
                    )
                    response = try await networkPolicy.execute(
                        rebuilt,
                        source: source,
                        transport: transport,
                        timeout: 300
                    )
                }
                let contentType = response.headers.first {
                    $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame
                }?.value.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines)
                try validateContentType(engine: engine, response: response, contentType: contentType)
                await cache.store(response.data, for: cacheKey)
                return .init(data: response.data, contentType: contentType, finalURL: response.finalURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch HTTPClientError.statusResponse(let response) {
                if try evaluateLoginCheckIfNeeded(engine: engine, source: source, response: response) {
                    let rebuilt = try urlBuilder.prepare(
                        engine.url,
                        context: context,
                        defaultHeaders: try BookSourceHeaderResolver().resolve(source)
                    )
                    let recovered = try await networkPolicy.execute(
                        rebuilt,
                        source: source,
                        transport: transport,
                        timeout: 300
                    )
                    let contentType = Self.contentType(from: recovered.headers)
                    try validateContentType(engine: engine, response: recovered, contentType: contentType)
                    await cache.store(recovered.data, for: cacheKey)
                    return .init(data: recovered.data, contentType: contentType, finalURL: recovered.finalURL)
                }
                lastError = HTTPClientError.statusResponse(response)
                if attempt == 5 { throw lastError }
            } catch let error as RuleEngineError {
                throw error
            } catch let error as EdgeTTSError {
                lastError = error
                if attempt >= 1 { throw error }
            } catch {
                lastError = error
                if attempt == 5 { throw error }
            }
        }
        throw lastError
    }

    public func audioStream(engine: HttpTTS, text: String, speechRate: Int) async throws -> HttpTTSAudioStream {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw HttpTTSServiceError.emptyText }
        try Self.requireLoginFields(engine)
        if edgeForwardURL(engine: engine, text: text, speechRate: speechRate) != nil {
            // 转发服务器网址改走内置 Edge（见 audio(...)）。
            let value = try await audio(engine: engine, text: text, speechRate: speechRate)
            return Self.bufferedStream(data: value.data, contentType: value.contentType, finalURL: value.finalURL)
        }
        let cacheKey = try Self.cacheKey(engine: engine, text: text, speechRate: speechRate)
        if let data = await cache.data(for: cacheKey) {
            return Self.bufferedStream(
                data: data,
                contentType: engine.contentType,
                finalURL: cacheURL(engine: engine)
            )
        }
        let requiresBufferedValidation = engine.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard !requiresBufferedValidation,
              let streamingTransport = transport as? any StreamingHTTPTransport else {
            let value = try await audio(engine: engine, text: text, speechRate: speechRate)
            return Self.bufferedStream(data: value.data, contentType: value.contentType, finalURL: value.finalURL)
        }
        let source = engine.bookSourceAdapter
        let context = URLTemplateContext(
            key: text,
            variables: ["speakText": text, "speakSpeed": String(speechRate)],
            source: source
        )
        let prepared = try urlBuilder.prepare(
            engine.url,
            context: context,
            defaultHeaders: try BookSourceHeaderResolver().resolve(source)
        )
        if EdgeTTSClient.isEdgeURL(prepared.url) || prepared.bodyJavaScript != nil || prepared.responseType != nil || prepared.proxy != nil || prepared.useWebView {
            let value = try await audio(engine: engine, text: text, speechRate: speechRate)
            return Self.bufferedStream(data: value.data, contentType: value.contentType, finalURL: value.finalURL)
        }
        let response = try await networkPolicy.executeStream(
            prepared,
            source: source,
            transport: streamingTransport,
            timeout: 300
        )
        let contentType = Self.contentType(from: response.headers)
        try validateStreamContentType(engine: engine, contentType: contentType)
        let upstream = response.chunks
        let cache = self.cache
        let cachedChunks = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                var complete = Data()
                if let length = response.expectedContentLength, length > 0, length <= Int64(Int.max) {
                    complete.reserveCapacity(Int(length))
                }
                do {
                    for try await chunk in upstream {
                        try Task.checkCancellation()
                        complete.append(chunk)
                        continuation.yield(chunk)
                    }
                    await cache.store(complete, for: cacheKey)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return .init(
            contentType: contentType,
            finalURL: response.finalURL,
            expectedContentLength: response.expectedContentLength,
            chunks: cachedChunks,
            isIncremental: true
        )
    }

    /// 规则里直接取 `getLoginInfoMap().get('X')` 的字段（如阿里云的 AppKey）没填时，
    /// 请求一定失败；提前给出能看懂的提示，而不是接口返回的错误或 JS 报错。
    static func requireLoginFields(_ engine: HttpTTS) throws {
        guard let expression = try? NSRegularExpression(
            pattern: #"getLoginInfoMap\(\)\s*(?:\.get\(\s*|\[\s*)['"]([^'"]+)['"]"#
        ) else { return }
        let url = engine.url
        let keys = expression.matches(in: url, range: NSRange(url.startIndex..., in: url)).compactMap {
            Range($0.range(at: 1), in: url).map { String(url[$0]) }
        }
        guard !keys.isEmpty else { return }
        let stored = BookSourceRuntimeStore.shared.get(sourceID: engine.bookSourceAdapter.bookSourceUrl, key: "loginInfo")
        let info = (stored.data(using: .utf8)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        } ?? [:]
        var missing: [String] = []
        for key in keys where !missing.contains(key) {
            let value = info[key].map { "\($0)" }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if value.isEmpty { missing.append(key) }
        }
        if !missing.isEmpty {
            throw HttpTTSServiceError.missingLoginFields(engine: engine.name, fields: missing)
        }
    }

    /// 朗读源拼出的网址是第三方微软发言人转发服务器时，返回对应的内置 Edge 网址。
    private func edgeForwardURL(engine: HttpTTS, text: String, speechRate: Int) -> URL? {
        let source = engine.bookSourceAdapter
        let context = URLTemplateContext(
            key: text,
            variables: ["speakText": text, "speakSpeed": String(speechRate)],
            source: source
        )
        guard let headers = try? BookSourceHeaderResolver().resolve(source),
              let probe = try? urlBuilder.prepare(engine.url, context: context, defaultHeaders: headers) else { return nil }
        return EdgeTTSClient.edgeEquivalent(of: probe.url)
    }

    private static func cacheKey(engine: HttpTTS, text: String, speechRate: Int) throws -> String {
        struct CacheInput: Encodable {
            let engine: HttpTTS
            let text: String
            let speechRate: Int
        }
        // Voices can share an endpoint and select their speaker through headers
        // or JavaScript. Include the complete configuration and source identity.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(CacheInput(engine: engine, text: text, speechRate: speechRate))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func bufferedStream(data: Data, contentType: String?, finalURL: URL) -> HttpTTSAudioStream {
        .init(
            contentType: contentType,
            finalURL: finalURL,
            expectedContentLength: Int64(data.count),
            chunks: AsyncThrowingStream { continuation in
                continuation.yield(data)
                continuation.finish()
            },
            isIncremental: false
        )
    }

    private static func contentType(from headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?
            .value.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cacheURL(engine: HttpTTS) -> URL {
        URL(string: engine.url.components(separatedBy: ",").first ?? "")
            ?? URL(fileURLWithPath: "/httpTTS-cache")
    }

    private func evaluateLoginCheckIfNeeded(engine: HttpTTS, source: BookSource, response: HTTPResponse) throws -> Bool {
        guard let script = engine.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines),
              !script.isEmpty else { return false }
        let headers = response.headers.mapValues(JSONValue.string)
        let input = JSONValue.object([
            "code": .number(Double(response.statusCode)),
            "body": .string(response.decodedText),
            "headers": .object(headers),
            "url": .string(response.finalURL.absoluteString)
        ])
        let wrapped = """
            (function () {
              var raw = result;
              var rebuildRequest = false;
              function header(name) {
                var wanted = String(name).toLowerCase();
                for (var key in raw.headers) if (key.toLowerCase() === wanted) return raw.headers[key];
                return null;
              }
              result = {
                code: function () { return raw.code; },
                statusCode: function () { return raw.code; },
                body: function () { return { string: function () { return raw.body; } }; },
                header: header,
                headers: function () { return { get: header }; },
                url: function () { return { toString: function () { return raw.url; } }; }
              };
              java.getHeaderMap = function () {
                return { putAll: function () {}, put: function () {} };
              };
              java.getResponse = function () { rebuildRequest = true; return result; };
              java.initUrl = function () { rebuildRequest = true; return result; };
              java.ruleUrl = raw.url;
              (function () {
                \(script)
              })();
              return { rebuildRequest: rebuildRequest };
            })()
            """
        let result = try JavaScriptRuleEvaluator().evaluate(
            script: wrapped,
            result: input,
            executionContext: .init(
                variables: ["speakSpeed": "", "speakText": ""],
                baseURL: response.finalURL.absoluteString,
                source: source
            )
        )
        if case .object(let object) = result.value,
           case .bool(let requested)? = object["rebuildRequest"] {
            return requested
        }
        return false
    }

    private func validateContentType(engine: HttpTTS, response: HTTPResponse, contentType: String?) throws {
        guard let contentType, !contentType.isEmpty else { return }
        if contentType == "application/json" || contentType.hasPrefix("text/") {
            throw HttpTTSServiceError.textResponse(contentType: contentType, body: response.decodedText)
        }
        guard let expected = engine.contentType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !expected.isEmpty else { return }
        let expression = try NSRegularExpression(pattern: expected)
        let range = NSRange(contentType.startIndex..., in: contentType)
        guard expression.firstMatch(in: contentType, range: range) != nil else {
            throw HttpTTSServiceError.invalidContentType(
                expected: expected,
                actual: contentType,
                body: response.decodedText
            )
        }
    }

    private func validateStreamContentType(engine: HttpTTS, contentType: String?) throws {
        guard let contentType, !contentType.isEmpty else { return }
        if contentType == "application/json" || contentType.hasPrefix("text/") {
            throw HttpTTSServiceError.textResponse(contentType: contentType, body: "TTS 返回了文本响应")
        }
        guard let expected = engine.contentType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !expected.isEmpty else { return }
        let expression = try NSRegularExpression(pattern: expected)
        let range = NSRange(contentType.startIndex..., in: contentType)
        guard expression.firstMatch(in: contentType, range: range) != nil else {
            throw HttpTTSServiceError.invalidContentType(expected: expected, actual: contentType, body: "")
        }
    }
}

public extension HttpTTS {
    var sourceKey: String { "httpTts:\(id)" }

    var bookSourceAdapter: BookSource {
        var source = BookSource(bookSourceUrl: sourceKey, bookSourceName: name)
        source.concurrentRate = concurrentRate
        source.loginUrl = loginUrl
        source.loginUi = loginUi
        source.header = header
        source.jsLib = jsLib
        source.enabledCookieJar = enabledCookieJar
        source.loginCheckJs = loginCheckJs
        source.lastUpdateTime = lastUpdateTime
        return source
    }
}

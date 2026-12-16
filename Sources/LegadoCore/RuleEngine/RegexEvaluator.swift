import Foundation

public struct RegexLimits: Sendable {
    public var maximumInputLength: Int
    public var maximumPatternLength: Int
    public var maximumMatches: Int

    public init(
        maximumInputLength: Int = 2_000_000,
        maximumPatternLength: Int = 8_192,
        maximumMatches: Int = 10_000
    ) {
        self.maximumInputLength = maximumInputLength
        self.maximumPatternLength = maximumPatternLength
        self.maximumMatches = maximumMatches
    }
}

public struct RegexEvaluator: Sendable {
    public var limits: RegexLimits

    public init(limits: RegexLimits = .init()) {
        self.limits = limits
    }

    public func captureGroups(pattern: String, input: String) throws -> [[String]] {
        guard pattern.count <= limits.maximumPatternLength else {
            throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则表达式超过长度限制")
        }
        guard input.utf16.count <= limits.maximumInputLength else {
            throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则输入超过长度限制")
        }
        guard !hasObviousNestedQuantifier(pattern) else {
            throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则包含高风险嵌套量词")
        }
        let expression: NSRegularExpression
        do {
            expression = try RegexCache.shared.expression(pattern)
        } catch {
            throw RuleEngineError.malformedRule(rule: pattern, detail: error.localizedDescription)
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        var captures: [[String]] = []
        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        var timedOut = false
        expression.enumerateMatches(in: input, options: .reportProgress, range: range) { match, _, stop in
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                timedOut = true
                stop.pointee = true
                return
            }
            guard let match else { return }
            if captures.count >= limits.maximumMatches {
                stop.pointee = true
                return
            }
            captures.append((0 ..< match.numberOfRanges).map { group in
                let range = match.range(at: group)
                guard range.location != NSNotFound, let swiftRange = Range(range, in: input) else { return "" }
                return String(input[swiftRange])
            })
        }
        if timedOut { throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则匹配超时（3000 ms）") }
        if captures.count >= limits.maximumMatches {
            throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则匹配数量超过限制")
        }
        return captures
    }

    public func replacing(
        pattern: String,
        in input: String,
        with replacement: String,
        firstOnly: Bool
    ) throws -> String {
        guard pattern.count <= limits.maximumPatternLength else {
            throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则表达式超过长度限制")
        }
        guard input.utf16.count <= limits.maximumInputLength else {
            throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则输入超过长度限制")
        }
        guard !hasObviousNestedQuantifier(pattern) else {
            throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则包含高风险嵌套量词")
        }
        let expression: NSRegularExpression
        do {
            expression = try RegexCache.shared.expression(pattern)
        } catch {
            if firstOnly { return replacement }
            return input.replacingOccurrences(of: pattern, with: replacement)
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        if firstOnly {
            let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
            var first: NSTextCheckingResult?
            var timedOut = false
            expression.enumerateMatches(in: input, options: .reportProgress, range: range) { match, _, stop in
                if DispatchTime.now().uptimeNanoseconds >= deadline {
                    timedOut = true
                    stop.pointee = true
                } else if let match {
                    first = match
                    stop.pointee = true
                }
            }
            if timedOut { throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则匹配超时（3000 ms）") }
            guard let first else { return "" }
            return expression.replacementString(for: first, in: input, offset: 0, template: replacement)
        }
        return try replacingStrict(pattern: pattern, in: input, with: replacement)
    }

    public func replacingStrict(pattern: String, in input: String, with replacement: String,
                                timeoutMilliseconds: Int64 = 3_000) throws -> String {
        try replacingStrict(pattern: pattern, in: input, timeoutMilliseconds: timeoutMilliseconds) { expression, match in
            expression.replacementString(for: match, in: input, offset: 0, template: replacement)
        }
    }

    /// Legado's JS replacement still expands capture references, while quoting
    /// backslashes returned by the script (quoteReplacementJs in the reference).
    func replacingStrict(pattern: String, in input: String, timeoutMilliseconds: Int64 = 3_000,
                         replacement: (String) throws -> String) throws -> String {
        let original = input as NSString
        return try replacingStrict(pattern: pattern, in: input, timeoutMilliseconds: timeoutMilliseconds) { expression, match in
            let template = try replacement(original.substring(with: match.range))
                .replacingOccurrences(of: "\\", with: "\\\\")
            return expression.replacementString(for: match, in: input, offset: 0, template: template)
        }
    }

    private func replacingStrict(pattern: String, in input: String, timeoutMilliseconds: Int64,
                                 replacement: (NSRegularExpression, NSTextCheckingResult) throws -> String) throws -> String {
        guard pattern.count <= limits.maximumPatternLength, input.utf16.count <= limits.maximumInputLength,
              !hasObviousNestedQuantifier(pattern) else {
            throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则超过资源限制或包含高风险嵌套量词")
        }
        let expression: NSRegularExpression
        do { expression = try RegexCache.shared.expression(pattern) }
        catch { throw RuleEngineError.malformedRule(rule: pattern, detail: error.localizedDescription) }
        let milliseconds = timeoutMilliseconds <= 0 ? 3_000 : min(timeoutMilliseconds, 60_000)
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(milliseconds) * 1_000_000
        let range = NSRange(location: 0, length: input.utf16.count)
        var matches: [NSTextCheckingResult] = []
        var timedOut = false
        var exceeded = false
        expression.enumerateMatches(in: input, options: .reportProgress, range: range) { match, _, stop in
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                timedOut = true
                stop.pointee = true
            } else if let match {
                if matches.count >= limits.maximumMatches { exceeded = true; stop.pointee = true }
                else { matches.append(match) }
            }
        }
        guard !timedOut else { throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则替换超时（\(milliseconds) ms）") }
        guard !exceeded else { throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则匹配数量超过限制") }
        let original = input as NSString
        var output = ""
        var offset = 0
        var outputLength = 0
        for match in matches {
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则替换超时（\(milliseconds) ms）")
            }
            let untouched = original.substring(with: NSRange(location: offset, length: match.range.location - offset))
            let replaced = try replacement(expression, match)
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                throw RuleEngineError.resourceLimit(rule: pattern, detail: "正则替换超时（\(milliseconds) ms）")
            }
            outputLength += untouched.utf16.count + replaced.utf16.count
            offset = NSMaxRange(match.range)
            guard outputLength <= limits.maximumInputLength * 2 else {
                throw RuleEngineError.resourceLimit(rule: pattern, detail: "替换结果超过长度限制")
            }
            output += untouched + replaced
        }
        let tail = original.substring(from: offset)
        guard outputLength + tail.utf16.count <= limits.maximumInputLength * 2 else {
            throw RuleEngineError.resourceLimit(rule: pattern, detail: "替换结果超过长度限制")
        }
        output += tail
        return output
    }

    private func hasObviousNestedQuantifier(_ pattern: String) -> Bool {
        RegexCache.shared.flag("nestedQuantifier", pattern: pattern) { Self.computeObviousNestedQuantifier(pattern) }
    }

    private static func computeObviousNestedQuantifier(_ pattern: String) -> Bool {
        // Reject clear cases such as (a+)+ and (\w*)*. A '+' inside a character
        // class/escape is not a quantifier, and bounded or delimited repeated
        // groups are not proof of catastrophic backtracking. Other expressions
        // remain protected by enumerateMatches' progress/deadline checks.
        let atom = #"^(?:\?:)?(?:\\[dDsSwW]|\\[^pPkKgG0-9]|\[(?:\\.|[^\]\\])*\]|[^\[\]()\\?*+{}|^$])(?:[+*]|\{[0-9]+,\})\??$"#
        guard let repeatedAtom = RegexCache.shared.optionalExpression(atom),
              let unbounded = RegexCache.shared.optionalExpression(#"^(?:[+*]|\{[0-9]+,\})(?!\+)"#) else { return false }
        var groups: [String.Index] = []
        var classDepth = 0
        var escaped = false
        for index in pattern.indices {
            let character = pattern[index]
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if character == "[" { classDepth += 1; continue }
            if character == "]", classDepth > 0 { classDepth -= 1; continue }
            guard classDepth == 0 else { continue }
            if character == "(" { groups.append(pattern.index(after: index)) }
            if character == ")", let start = groups.popLast() {
                let inner = String(pattern[start..<index])
                let suffix = String(pattern[pattern.index(after: index)...])
                if repeatedAtom.firstMatch(in: inner, range: NSRange(inner.startIndex..., in: inner)) != nil,
                   unbounded.firstMatch(in: suffix, range: NSRange(suffix.startIndex..., in: suffix)) != nil { return true }
            }
        }
        return false
    }
}

/// 编译失败时抛出的错误：保留 NSRegularExpression 原始的错误描述，
/// 调用方取 `localizedDescription` 与直接编译时一致。
public struct RegexCompileError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// 进程级正则编译缓存（带锁的 LRU）。
///
/// 规则引擎、净化规则、URL 模板里的正则大多是同一批模式反复使用（目录 2000 章 × 每章多条规则），
/// 每次 `NSRegularExpression(pattern:)` 都重新编译。NSRegularExpression 本身不可变、可跨线程使用，
/// 所以按 (pattern, options) 缓存编译结果；编译失败也缓存错误描述，避免反复编译坏规则。
/// 容量有上限，满了按最近使用时间淘汰最旧的 1/4（不是整体清空），常用的几百条净化规则不会被挤掉。
public final class RegexCache: @unchecked Sendable {
    public static let shared = RegexCache()

    private struct Key: Hashable {
        let pattern: String
        let options: UInt
    }

    private struct Entry {
        let expression: NSRegularExpression?
        let error: String?
        var tick: UInt64
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var flags: [String: (value: Bool, tick: UInt64)] = [:]
    private var tick: UInt64 = 0
    public let capacity: Int

    public init(capacity: Int = 1_024) {
        self.capacity = max(8, capacity)
    }

    /// 已缓存的编译结果数（测试用）。
    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        flags.removeAll()
    }

    /// 取（或编译并缓存）一个正则。编译失败时抛出 `RegexCompileError`，描述与原始错误相同。
    public func expression(_ pattern: String, options: NSRegularExpression.Options = []) throws -> NSRegularExpression {
        let key = Key(pattern: pattern, options: options.rawValue)
        lock.lock()
        tick &+= 1
        if var entry = entries[key] {
            entry.tick = tick
            entries[key] = entry
            lock.unlock()
            if let expression = entry.expression { return expression }
            throw RegexCompileError(message: entry.error ?? "正则表达式无效")
        }
        lock.unlock()

        // 编译放在锁外：长模式编译较慢，不阻塞其他线程取缓存。
        let compiled: NSRegularExpression?
        let failure: String?
        do {
            compiled = try NSRegularExpression(pattern: pattern, options: options)
            failure = nil
        } catch {
            compiled = nil
            failure = error.localizedDescription
        }

        lock.lock()
        tick &+= 1
        entries[key] = Entry(expression: compiled, error: failure, tick: tick)
        if entries.count > capacity { evictOldest() }
        lock.unlock()

        if let compiled { return compiled }
        throw RegexCompileError(message: failure ?? "正则表达式无效")
    }

    /// 与 `try? NSRegularExpression(...)` 等价的便捷写法。
    public func optionalExpression(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? expression(pattern, options: options)
    }

    /// 缓存一个只依赖 pattern 的布尔判断（例如“是否含高风险嵌套量词”）。
    func flag(_ name: String, pattern: String, compute: () -> Bool) -> Bool {
        let key = name + "\u{1F}" + pattern
        lock.lock()
        tick &+= 1
        if let cached = flags[key] {
            flags[key] = (cached.value, tick)
            lock.unlock()
            return cached.value
        }
        lock.unlock()
        let value = compute()
        lock.lock()
        tick &+= 1
        flags[key] = (value, tick)
        if flags.count > capacity {
            let drop = flags.sorted { $0.value.tick < $1.value.tick }.prefix(flags.count - capacity * 3 / 4)
            for item in drop { flags[item.key] = nil }
        }
        lock.unlock()
        return value
    }

    /// 调用方已持锁。
    private func evictOldest() {
        let target = capacity * 3 / 4
        let drop = entries.sorted { $0.value.tick < $1.value.tick }.prefix(max(0, entries.count - target))
        for item in drop { entries[item.key] = nil }
    }
}

/// 带锁的有界缓存（近似 LRU：满了淘汰最久未用的 1/4）。用于规则解析结果等纯函数结果的缓存。
public final class BoundedCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Key: (value: Value, tick: UInt64)] = [:]
    private var tick: UInt64 = 0
    public let capacity: Int

    public init(capacity: Int) { self.capacity = max(8, capacity) }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return storage.count
    }

    public func value(for key: Key) -> Value? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = storage[key] else { return nil }
        tick &+= 1
        storage[key] = (entry.value, tick)
        return entry.value
    }

    public func insert(_ value: Value, for key: Key) {
        lock.lock(); defer { lock.unlock() }
        tick &+= 1
        storage[key] = (value, tick)
        guard storage.count > capacity else { return }
        let drop = storage.sorted { $0.value.tick < $1.value.tick }.prefix(storage.count - capacity * 3 / 4)
        for item in drop { storage[item.key] = nil }
    }

    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        storage.removeAll()
    }
}

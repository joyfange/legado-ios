import UIKit
import UniformTypeIdentifiers

/// 分享扩展「导入墨卷」：直接从分享面板拿到文件（不走系统「用其他应用打开」那条路），
/// 复制进 App Group 的 ShareInbox，再拉起墨卷导入。App Group 不可用（签名工具没带上）时，
/// 退而把文件放进剪贴板，墨卷打开后从剪贴板取。
final class ShareViewController: UIViewController {
    static let groupID = "group.com.epiboly.legado"
    static let pasteType = "com.epiboly.legado.shared-book"
    static let pasteNameType = "com.epiboly.legado.shared-book-name"

    private let label = UILabel()
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.96)
        label.text = "正在送到墨卷…"
        label.textAlignment = .center
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .headline)
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let group = DispatchGroup()
        let lock = NSLock()
        var saved: [URL] = []
        var pasted: [(Data, String)] = []
        /// 分享来的链接（书源地址、legado:// / yuedu:// 导入链接）。
        var links: [URL] = []
        let inbox = Self.sharedInbox()
        /// 分享来的一段文字：只有一个链接时当链接导入；否则存成文件（书源 JSON 存成 .json，其余 .txt），交给主应用识别。
        func keepText(_ raw: String) {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            if !text.contains("\n"), !text.contains(" "), let url = URL(string: text), Self.importLink(for: url) != nil {
                lock.lock(); links.append(url); lock.unlock()
                return
            }
            let isJSON = text.hasPrefix("[") || text.hasPrefix("{") || text.hasPrefix("```")
            let name = isJSON ? "分享的书源.json" : "分享的文字.txt"
            let data = Data(text.utf8)
            if let inbox {
                let target = Self.uniqueURL(in: inbox, name: name)
                if (try? data.write(to: target, options: .atomic)) != nil {
                    lock.lock(); saved.append(target); lock.unlock()
                    return
                }
            }
            lock.lock(); pasted.append((data, name)); lock.unlock()
        }
        for provider in providers {
            // 只有链接（Safari、书源网站分享的书源地址）：交给主应用按导入链接处理。
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               Self.bestFileType(for: provider) == nil {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    var url = item as? URL
                    if url == nil, let text = item as? String { url = URL(string: text) }
                    if url == nil, let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                    if let url, Self.importLink(for: url) != nil { lock.lock(); links.append(url); lock.unlock() }
                }
                continue
            }
            guard let type = Self.bestType(for: provider) else { continue }
            group.enter()
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                defer { group.leave() }
                guard let url else {
                    // 纯文字（复制的书源 JSON、导入链接）没有文件形式：按文字读出来。
                    if UTType(type)?.conforms(to: .text) == true {
                        group.enter()
                        provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                            defer { group.leave() }
                            if let text = item as? String { keepText(text) }
                            else if let data = item as? Data, let text = String(data: data, encoding: .utf8) { keepText(text) }
                            else if let url = item as? URL, url.isFileURL, let text = try? String(contentsOf: url) { keepText(text) }
                        }
                    }
                    return
                }
                let name = Self.fileName(provider: provider, url: url, type: type)
                if let inbox {
                    let target = Self.uniqueURL(in: inbox, name: name)
                    if (try? FileManager.default.copyItem(at: url, to: target)) != nil {
                        lock.lock(); saved.append(target); lock.unlock()
                        return
                    }
                }
                if let data = try? Data(contentsOf: url) {
                    lock.lock(); pasted.append((data, name)); lock.unlock()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            if !pasted.isEmpty {
                // 只放第一本（剪贴板一次一份）；有 App Group 时不会走到这里。
                let (data, name) = pasted[0]
                UIPasteboard.general.items = [[Self.pasteType: data, Self.pasteNameType: Data(name.utf8)]]
            }
            let count = saved.count + (pasted.isEmpty ? 0 : 1)
            if count == 0, let link = links.first, let target = Self.importLink(for: link) {
                self.label.text = "已送到墨卷，正在导入…"
                self.openHostApp(target)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.finish() }
                return
            }
            guard count > 0 else {
                self.label.text = "没有拿到可以导入的文件"
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.finish() }
                return
            }
            self.label.text = "已送到墨卷，正在打开…"
            let via = saved.isEmpty ? "pasteboard" : "group"
            if let url = URL(string: "mojuanimport://import-shared?via=\(via)") { self.openHostApp(url) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.finish() }
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    /// 分享扩展不能直接调 UIApplication.shared：沿响应链找到应用对象再调它的打开方法。
    private func openHostApp(_ url: URL) {
        var responder: UIResponder? = self
        let modern = NSSelectorFromString("openURL:options:completionHandler:")
        while let current = responder {
            if let application = current as? UIApplication {
                if application.responds(to: modern) {
                    typealias OpenFunction = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                    let function = unsafeBitCast(application.method(for: modern), to: OpenFunction.self)
                    function(application, modern, url as NSURL, NSDictionary(), nil)
                    return
                }
                break
            }
            responder = current.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }

    static func sharedInbox() -> URL? {
        guard let container = AppGroupLocator.container?.url else { return nil }
        let inbox = container.appendingPathComponent("ShareInbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        return FileManager.default.isWritableFile(atPath: inbox.path) ? inbox : nil
    }

    /// 分享来的链接怎么交给主应用：legado:// / yuedu:// 导入链接原样打开；http(s) 地址包成
    /// `mojuanimport://import/auto?src=…`（主应用按书源导入，下载下来是书源 JSON / 订阅清单就导入）。
    static func importLink(for url: URL) -> URL? {
        let scheme = url.scheme?.lowercased() ?? ""
        if ["legado", "yuedu", "mojuanimport"].contains(scheme) { return url }
        guard ["http", "https"].contains(scheme), url.host?.isEmpty == false,
              let encoded = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: "mojuanimport://import/auto?src=" + encoded)
    }

    /// 只看文件类的类型（不含纯文字、链接）：有文件时优先当文件导入。
    static func bestFileType(for provider: NSItemProvider) -> String? {
        let ids = provider.registeredTypeIdentifiers
        return ids.first(where: {
            guard let type = UTType($0) else { return false }
            return type.conforms(to: .data) && !type.conforms(to: .url) && !type.conforms(to: .text)
        }) ?? ids.first(where: { UTType($0)?.conforms(to: .fileURL) == true })
    }

    static func bestType(for provider: NSItemProvider) -> String? {
        let ids = provider.registeredTypeIdentifiers
        // MOBI / AZW3 / Markdown / HTML 也收（墨卷导入时转成 EPUB），PDF / CBZ 原样导入（固定页阅读器）；
        // Markdown、HTML 放在纯文本前面，免得被当成 TXT 拿走。
        var preferred = ["org.idpf.epub-container", "org.mobipocket.mobi", "com.amazon.azw", "com.amazon.azw3",
                         "com.amazon.mobi8-ebook", "com.amazon.mobi-ebook", "net.daringfireball.markdown"]
        // 音频（有声书）原样导入，用有声书播放器听。
        preferred += ["com.adobe.pdf", "com.macitbetter.cbz-archive", "public.audio", "public.html", "public.xhtml",
                      "public.plain-text", "public.zip-archive", "public.json"]
        for want in preferred {
            guard let wanted = UTType(want) else { continue }
            if let id = ids.first(where: { UTType($0)?.conforms(to: wanted) == true }) { return id }
        }
        if let id = ids.first(where: { UTType($0)?.conforms(to: .data) == true && UTType($0)?.conforms(to: .url) != true }) { return id }
        return ids.first(where: { $0 == UTType.fileURL.identifier })
    }

    static func fileName(provider: NSItemProvider, url: URL, type: String) -> String {
        var name = provider.suggestedName ?? url.lastPathComponent
        if name.isEmpty { name = url.lastPathComponent }
        name = name.replacingOccurrences(of: "/", with: "_")
        let ext = (name as NSString).pathExtension.lowercased()
        var known = ["epub", "txt", "zip", "json", "mobi", "azw3", "azw", "prc", "md", "markdown"]
        known += ["cbz", "html", "htm", "xhtml", "pdf", "mp3", "m4a", "m4b", "aac", "flac", "wav"]
        if ext.isEmpty || !known.contains(ext) {
            let urlExt = url.pathExtension.lowercased()
            if known.contains(urlExt) {
                name = (name as NSString).deletingPathExtension + "." + urlExt
            } else if let preferred = UTType(type)?.preferredFilenameExtension, !preferred.isEmpty, ext.isEmpty {
                name += "." + preferred
            }
        }
        return name
    }

    static func uniqueURL(in folder: URL, name: String) -> URL {
        var target = folder.appendingPathComponent(name)
        var index = 2
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)")
            index += 1
        }
        return target
    }
}

/// App Group 的实际组名：签名工具常把写死的 group.com.epiboly.legado 换成证书自己的组名（例如 group.xxx.yyy），
/// 写死的名字就打不开共享文件夹。这里在运行时从本程序的签名权限（可执行文件里的代码签名 entitlements）
/// 和 embedded.mobileprovision 里读出实际的 App Group 列表：写死的那个还在就用它，否则用第一个能打开的。
/// 主应用和分享扩展各读各的签名；同一个签名工具给两者配的是同一个组，所以会落到同一个文件夹。
enum AppGroupLocator {
    static let preferred = "group.com.epiboly.legado"

    /// 能用的 App Group 容器；一个都打不开（签名把 App Group 删掉了）时为 nil。
    static let container: (group: String, url: URL)? = {
        var candidates = [preferred]
        for group in signedGroups() where !candidates.contains(group) { candidates.append(group) }
        for group in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
                return (group, url)
            }
        }
        return nil
    }()

    /// 签名里声明的 App Group（代码签名 entitlements 优先，其次描述文件）。
    static func signedGroups() -> [String] {
        var result: [String] = []
        for groups in [codeSignatureGroups(), provisioningGroups()] {
            for group in groups where !result.contains(group) { result.append(group) }
        }
        return result
    }

    private static func groups(in plist: Data) -> [String] {
        guard let object = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil),
              let dictionary = object as? [String: Any] else { return [] }
        let entitlements = (dictionary["Entitlements"] as? [String: Any]) ?? dictionary
        return (entitlements["com.apple.security.application-groups"] as? [String]) ?? []
    }

    /// embedded.mobileprovision 是 CMS 签名包着的 XML plist：取出 <?xml … </plist> 那一段。
    private static func provisioningGroups() -> [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return [] }
        return groups(in: data.subdata(in: start.lowerBound..<end.upperBound))
    }

    /// 可执行文件的 LC_CODE_SIGNATURE → 签名 SuperBlob → entitlements blob（0xfade7171）里的 XML plist。
    private static func codeSignatureGroups() -> [String] {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count > 64 else { return [] }
        func be32(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= data.count else { return nil }
            return data[data.startIndex + offset..<data.startIndex + offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        func le32(_ offset: Int) -> UInt32? { be32(offset).map { $0.byteSwapped } }
        // 胖二进制：挑 arm64 那一片（CPU_TYPE_ARM64 = 0x0100000c），没有就第一片。
        var sliceOffset = 0
        if be32(0) == 0xcafebabe, let count = be32(4) {
            var chosen: Int?
            for index in 0..<Int(min(count, 8)) {
                let entry = 8 + index * 20
                guard let cpu = be32(entry), let offset = be32(entry + 8) else { break }
                if chosen == nil || cpu == 0x0100000c { chosen = Int(offset) }
                if cpu == 0x0100000c { break }
            }
            sliceOffset = chosen ?? 0
        }
        guard le32(sliceOffset) == 0xfeedfacf, let commandCount = le32(sliceOffset + 16) else { return [] }
        var cursor = sliceOffset + 32
        var signature: (offset: Int, size: Int)?
        for _ in 0..<Int(min(commandCount, 4096)) {
            guard let command = le32(cursor), let size = le32(cursor + 4), size >= 8 else { break }
            if command == 0x1d, let offset = le32(cursor + 8), let length = le32(cursor + 12) {
                signature = (sliceOffset + Int(offset), Int(length))
                break
            }
            cursor += Int(size)
        }
        guard let signature, be32(signature.offset) == 0xfade0cc0, let count = be32(signature.offset + 8) else { return [] }
        for index in 0..<Int(min(count, 64)) {
            let entry = signature.offset + 12 + index * 8
            guard let blobOffset = be32(entry + 4) else { break }
            let blob = signature.offset + Int(blobOffset)
            guard be32(blob) == 0xfade7171, let length = be32(blob + 4), length > 8,
                  blob + Int(length) <= data.count else { continue }
            return groups(in: data.subdata(in: data.startIndex + blob + 8..<data.startIndex + blob + Int(length)))
        }
        return []
    }
}

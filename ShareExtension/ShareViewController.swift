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
        let inbox = Self.sharedInbox()
        for provider in providers {
            guard let type = Self.bestType(for: provider) else { continue }
            group.enter()
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                defer { group.leave() }
                guard let url else { return }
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
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { return nil }
        let inbox = container.appendingPathComponent("ShareInbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        return FileManager.default.isWritableFile(atPath: inbox.path) ? inbox : nil
    }

    static func bestType(for provider: NSItemProvider) -> String? {
        let ids = provider.registeredTypeIdentifiers
        let preferred = ["org.idpf.epub-container", "public.plain-text", "public.zip-archive", "public.json"]
        for want in preferred {
            if let id = ids.first(where: { UTType($0)?.conforms(to: UTType(want) ?? .data) == true }) { return id }
        }
        if let id = ids.first(where: { UTType($0)?.conforms(to: .data) == true && UTType($0)?.conforms(to: .url) != true }) { return id }
        return ids.first(where: { $0 == UTType.fileURL.identifier })
    }

    static func fileName(provider: NSItemProvider, url: URL, type: String) -> String {
        var name = provider.suggestedName ?? url.lastPathComponent
        if name.isEmpty { name = url.lastPathComponent }
        name = name.replacingOccurrences(of: "/", with: "_")
        let ext = (name as NSString).pathExtension.lowercased()
        if ext.isEmpty || !["epub", "txt", "zip", "json"].contains(ext) {
            let urlExt = url.pathExtension.lowercased()
            if ["epub", "txt", "zip", "json"].contains(urlExt) {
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

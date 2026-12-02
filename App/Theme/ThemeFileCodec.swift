import Foundation
import CryptoKit
import UniformTypeIdentifiers

/// 墨卷主题文件（.mjtheme）：外观主题、阅读主题、章节标题样式、正则高亮规则、段评气泡样式导出时都打成这种文件。
///
/// 文件结构：`MJTHEME` 7 字节标记 + 1 字节版本 + AES-GCM 密文（nonce + 密文 + 标签）。
/// 明文 = 种类标识 + 换行 + zlib 压缩后的 JSON。
/// 别的应用、文本编辑器打开只能看到乱码；只有墨卷阅读能解开并导入。
/// 密钥写在应用里，用来防止被直接查看、修改和被别的软件导入，不是用密码保护的加密。
enum ThemeFileCodec {
    static let fileExtension = "mjtheme"
    static let typeIdentifier = "com.epiboly.legado.theme"
    static var contentType: UTType { UTType(exportedAs: typeIdentifier, conformingTo: .data) }
    /// 文件选择器里可选的类型：新的加密文件 + 旧版导出的 JSON。
    static var importTypes: [UTType] { [contentType, .json, .data] }

    private static let magic = Array("MJTHEME".utf8)
    private static let version: UInt8 = 1

    enum Kind: String, CaseIterable {
        case appTheme = "app"
        case readerTheme = "reader"
        case titleStyle = "title"
        case highlightRules = "highlight"
        case bubbleStyle = "bubble"

        var title: String {
            switch self {
            case .appTheme: "外观主题"
            case .readerTheme: "阅读主题"
            case .titleStyle: "章节标题样式"
            case .highlightRules: "正则高亮规则"
            case .bubbleStyle: "段评气泡样式"
            }
        }

        /// 在哪里导入。
        var location: String {
            switch self {
            case .appTheme: "我的 → 外观主题 → 导入主题"
            case .readerTheme: "阅读页 → 设置 → 阅读主题 → 导入"
            case .titleStyle: "阅读页 → 设置 → 章节标题 → 导入"
            case .highlightRules: "阅读页 → 设置 → 正则高亮 → 导入"
            case .bubbleStyle: "阅读页 → 设置 → 段评气泡 → 导入"
            }
        }
    }

    enum CodecError: LocalizedError {
        case unreadable
        case wrongKind(expected: Kind, actual: Kind)
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .unreadable: "这不是墨卷阅读导出的主题文件，或文件已损坏。"
            case .tooLarge: "文件太大，无法导入。"
            case .wrongKind(let expected, let actual):
                "这是「\(actual.title)」文件，不是\(expected.title)。请到「\(actual.location)」导入。"
            }
        }
    }

    // 密钥：拆成两段异或保存，不以明文出现在安装包里。
    private static let keyA: [UInt8] = [0x4d, 0x9e, 0x21, 0xc7, 0x5a, 0x13, 0xe8, 0x77, 0x02, 0xbd, 0x64, 0x3f, 0xa1, 0x58, 0xd6, 0x0c,
                                        0x97, 0x2e, 0x7b, 0xf4, 0x31, 0x88, 0x5d, 0xca, 0x16, 0xe3, 0x4a, 0xb9, 0x70, 0x0f, 0xd2, 0x65]
    private static let keyB: [UInt8] = [0x20, 0xf1, 0x4b, 0xb2, 0x34, 0x4c, 0x9c, 0x1f, 0x67, 0xd0, 0x01, 0x6c, 0xc4, 0x2a, 0xbf, 0x6d,
                                        0xfb, 0x41, 0x1a, 0x90, 0x6e, 0xe5, 0x32, 0xa0, 0x63, 0x86, 0x3b, 0xcc, 0x15, 0x50, 0xa1, 0x14]
    private static var key: SymmetricKey {
        let raw = zip(keyA, keyB).map { $0 ^ $1 }
        return SymmetricKey(data: SHA256.hash(data: Data(raw) + Data("legado.ios.theme.v1".utf8)))
    }

    static func isSealed(_ data: Data) -> Bool {
        data.count > magic.count + 1 && Array(data.prefix(magic.count)) == magic
    }

    /// 打包：JSON → 压缩 → 加密。
    static func seal(_ json: Data, kind: Kind) throws -> Data {
        let compressed = try (json as NSData).compressed(using: .zlib) as Data
        var plain = Data((kind.rawValue + "\n").utf8)
        plain.append(compressed)
        let box = try AES.GCM.seal(plain, using: key)
        guard let combined = box.combined else { throw CodecError.unreadable }
        var output = Data(magic)
        output.append(version)
        output.append(combined)
        return output
    }

    /// 解包：返回文件里的种类和 JSON。旧版导出的明文 JSON 直接按内容判断种类。
    static func open(_ data: Data) throws -> (kind: Kind?, json: Data) {
        guard data.count <= 150_000_000 else { throw CodecError.tooLarge }
        guard isSealed(data) else {
            return (sniff(data), data)
        }
        let body = data.dropFirst(magic.count + 1)
        guard let box = try? AES.GCM.SealedBox(combined: body),
              let plain = try? AES.GCM.open(box, using: key),
              let newline = plain.firstIndex(of: 0x0A),
              let kind = Kind(rawValue: String(decoding: plain[plain.startIndex..<newline], as: UTF8.self)) else {
            throw CodecError.unreadable
        }
        let compressed = plain[plain.index(after: newline)...]
        guard let json = try? (Data(compressed) as NSData).decompressed(using: .zlib) as Data else {
            throw CodecError.unreadable
        }
        return (kind, json)
    }

    /// 导入时用：解开并核对种类，种类不对时告诉用户该去哪里导入。
    static func open(_ data: Data, expecting expected: Kind) throws -> Data {
        let result = try open(data)
        if let kind = result.kind, kind != expected {
            throw CodecError.wrongKind(expected: expected, actual: kind)
        }
        return result.json
    }

    static func open(contentsOf url: URL, expecting expected: Kind) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try open(Data(contentsOf: url), expecting: expected)
    }

    /// 导出：写到单独的临时目录（同名旧文件不会被分享面板复用），文件名是「名字.mjtheme」。
    static func write(_ json: Data, kind: Kind, name: String) -> URL? {
        guard let sealed = try? seal(json, kind: kind) else { return nil }
        let safe = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("theme-export-" + UUID().uuidString)
        let url = folder.appendingPathComponent((safe.isEmpty ? kind.title : safe) + "." + fileExtension)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try sealed.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: 分享码

    static let shareCodePrefix = "墨卷主题码："

    /// 分享码：一段可以直接发到微信 / QQ 的文字，内容就是加密后的主题文件（base64）。
    static func shareCode(_ json: Data, kind: Kind) -> String? {
        guard let sealed = try? seal(json, kind: kind) else { return nil }
        return shareCodePrefix + sealed.base64EncodedString()
    }

    /// 从一段文字里取出分享码（前后有别的文字、换行也能认出来）；不是分享码返回 nil。
    static func data(fromShareCode text: String) -> Data? {
        guard let range = text.range(of: shareCodePrefix) else { return nil }
        let body = text[range.upperBound...]
            .prefix { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=" || $0.isWhitespace }
            .filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: String(body)), isSealed(data) else { return nil }
        return data
    }

    /// 旧版明文 JSON：按内容判断是哪种文件（判断不出返回 nil，交给各自的导入去试）。
    static func sniff(_ data: Data) -> Kind? {
        guard let object = try? JSONSerialization.jsonObject(with: data.prefix(20_000_000)) else { return nil }
        if let dict = object as? [String: Any] {
            switch dict["format"] as? String {
            case ThemeExportPackage.formatID: return .appTheme
            case "legado.ios.readerTheme": return .readerTheme
            case "legado.ios.titleStyle": return .titleStyle
            case "legado.ios.highlightRules": return .highlightRules
            case "legado.ios.bubbleStyles": return .bubbleStyle
            default: break
            }
            // 更早的外观主题文件只有主题本身（没有 format）。
            if dict["backgroundStyle"] != nil, dict["light"] != nil, dict["dark"] != nil { return .appTheme }
        }
        return nil
    }

    /// 从别的应用打开的文件是不是主题类文件（.mjtheme，或旧版带主题标记的 JSON）。
    static func recognizes(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == fileExtension { return true }
        guard ext == "json" else { return false }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return false }
        let kind = sniff(data)
        return kind == .appTheme || kind == .readerTheme
    }
}

// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader), Modules/Core/EPUB/EPUBPackageArchive.swift;
// adapted for 墨卷 (Legado iOS). See THIRD_PARTY_NOTICES.md.

import CryptoKit
import Foundation
import ZIPFoundation

/// Packs the files of an EPUB that a converter wrote (MOBI, Markdown) into
/// one OCF archive: `mimetype` first and stored, as OCF requires, then every entry
/// deflated (unless marked stored), in the order given.
///
/// 墨卷: synchronous, on the plain ZIPFoundation 0.9.20 API (Yuedu uses Readium's
/// async fork); entries are written straight from memory, no staging folder.
enum EPUBPackageArchive {
    struct Entry {
        enum Content {
            case data(Data)
            /// A file already on disk.
            case file(URL)
        }

        /// The path inside the archive, e.g. `OPS/package.opf`.
        var path: String
        var content: Content
        /// 墨卷: false 时原样存储不压缩（JPEG / PNG 等本身已压缩的图片，再压一遍只是白费时间）。
        var compressed: Bool = true

        static func data(_ path: String, _ data: Data) -> Entry { Entry(path: path, content: .data(data)) }
        static func text(_ path: String, _ text: String) -> Entry { Entry(path: path, content: .data(Data(text.utf8))) }
        static func file(_ path: String, _ url: URL) -> Entry { Entry(path: path, content: .file(url)) }
    }

    /// The container both converters write: the package document is `OPS/package.opf`.
    static let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="OPS/package.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>

        """

    /// The date every converted package carries (entries' ZIP dates and
    /// `dcterms:modified`). 墨卷: fixed, so converting the same file twice gives the
    /// same bytes and the shelf recognises a re-imported book as the one it has.
    static let fixedDate = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01 00:00:00 UTC

    /// Writes `entries` to `url`, replacing any file there.
    static func write(_ entries: [Entry], to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let archive = try Archive(url: url, accessMode: .create)
        try add(.data("mimetype", Data("application/epub+zip".utf8)), to: archive, compression: .none)
        var written: Set<String> = ["mimetype"]
        for entry in entries where written.insert(entry.path).inserted {
            try add(entry, to: archive, compression: entry.compressed ? .deflate : .none)
        }
    }

    private static func add(_ entry: Entry, to archive: Archive, compression: CompressionMethod) throws {
        let data: Data
        switch entry.content {
        case .data(let value): data = value
        case .file(let url): data = try Data(contentsOf: url, options: .mappedIfSafe)
        }
        try archive.addEntry(with: entry.path, type: .file, uncompressedSize: Int64(data.count),
                             modificationDate: fixedDate, compressionMethod: compression) { position, size in
            let start = Int(position)
            return data.subdata(in: start..<min(start + size, data.count))
        }
    }

    /// `fixedDate` as `dcterms:modified` wants it: `2000-01-01T00:00:00Z`.
    static func modifiedTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: fixedDate)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

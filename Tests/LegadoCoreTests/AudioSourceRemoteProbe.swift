import Foundation
import Testing
@testable import LegadoCore

// 只在手动探测时运行：LEGADO_AUDIO_PROBE_FILE 指向下载好的有声书书源 JSON（不随仓库分发）。
// 走真实网络：发现分区 → 发现第一页 → 详情 → 目录 → 第一章的音频地址，打印每一步的结果和耗时。
struct AudioSourceRemoteProbe {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LEGADO_AUDIO_PROBE_FILE"] != nil))
    func sampleAudioPipeline() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["LEGADO_AUDIO_PROBE_FILE"])
        let sources = try BookSourceImporter().decode(Data(contentsOf: URL(fileURLWithPath: path)))
        for source in sources {
            func elapsed(_ start: Date) -> String { String(format: "%.1fs", Date().timeIntervalSince(start)) }
            print("AUDIO_SOURCE \(source.bookSourceName) type=\(source.bookSourceType)")
            let explore = BookExploreService()
            var started = Date()
            let kinds = await explore.kinds(for: source)
            let kindTitles = kinds.kinds.filter { $0.navigableURL != nil }.map(\.title)
            let kindDiagnostics = kinds.diagnostics.map { "\($0.code): \($0.message.prefix(200))" }
            print("AUDIO_KINDS \(elapsed(started)) count=\(kinds.kinds.count) urls=\(kindTitles) diag=\(kindDiagnostics)")
            var picked: SearchBook?
            for kind in kinds.kinds.filter({ $0.navigableURL != nil }).prefix(4) {
                started = Date()
                let outcome = await explore.explore(source: source, kind: kind, page: 1)
                let first = outcome.books.first.map { "\($0.name)|\($0.bookURL)" } ?? "-"
                let diagnostics = outcome.diagnostics.prefix(3).map { "\($0.code): \($0.message.prefix(200))" }
                print("AUDIO_EXPLORE [\(kind.title)] \(elapsed(started)) books=\(outcome.books.count) first=\(first) diag=\(diagnostics)")
                if picked == nil { picked = outcome.books.first }
            }
            guard let book = picked else { print("AUDIO_STOP no book"); continue }
            let service = NetworkBookService()
            started = Date()
            let detail = await service.loadDetail(searchBook: book, source: source)
            let intro = (detail.book.intro ?? "").prefix(80).replacingOccurrences(of: "\n", with: "⏎")
            let detailDiagnostics = detail.diagnostics.prefix(3).map { "\($0.code): \($0.message.prefix(200))" }
            print("AUDIO_DETAIL \(elapsed(started)) name=\(detail.book.name) type=\(detail.book.type) toc=\(detail.book.tocUrl) intro=\(intro) diag=\(detailDiagnostics)")
            started = Date()
            let toc = await service.loadChapters(book: detail.book, source: source)
            let tocDiagnostics = toc.diagnostics.prefix(3).map { "\($0.code): \($0.message.prefix(200))" }
            print("AUDIO_TOC \(elapsed(started)) count=\(toc.chapters.count) diag=\(tocDiagnostics)")
            for chapter in toc.chapters.prefix(3) { print("AUDIO_CHAPTER \(chapter.title) => \(chapter.url.prefix(220))") }
            guard let first = toc.chapters.first(where: { !$0.isVolume }) else { continue }
            started = Date()
            let media = await service.loadMediaContent(book: detail.book, chapter: first, source: source)
            let stream = OnlineAudioStream.parse(media.content)
            let direct = NetworkBookService.readsChapterURLAsMedia(book: detail.book, chapter: first, source: source)
            let mediaDiagnostics = media.diagnostics.prefix(3).map { "\($0.code): \($0.message.prefix(200))" }
            print("AUDIO_STREAM \(elapsed(started)) direct=\(direct) url=\(stream?.url.absoluteString.prefix(220) ?? "nil") content=\(media.content.prefix(160)) diag=\(mediaDiagnostics)")
            if let url = stream?.url {
                var request = URLRequest(url: url, timeoutInterval: 30)
                request.httpMethod = "HEAD"
                for (key, value) in (try? BookSourceHeaderResolver().resolve(source)) ?? [:] {
                    request.setValue(value, forHTTPHeaderField: key)
                }
                let response = (try? await URLSession.shared.data(for: request))?.1 as? HTTPURLResponse
                let type = response?.value(forHTTPHeaderField: "Content-Type") ?? "-"
                print("AUDIO_HEAD status=\(response?.statusCode ?? -1) type=\(type)")
            }
        }
    }
}

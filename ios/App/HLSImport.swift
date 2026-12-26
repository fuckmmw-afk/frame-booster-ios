import Foundation
import SmoothCore

enum HLSImport {
    static func matches(_ file: URL, url: URL, mime: String) throws -> Bool {
        if url.pathExtension.lowercased() == "m3u8" || mime.contains("mpegurl") { return true }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return try input.read(upToCount: 7) == Data("#EXTM3U".utf8)
    }

    static func save(_ playlist: URL, base: URL, session: URLSession,
                     progress: @MainActor (String) -> Void, depth: Int = 0) async throws -> URL {
        guard depth < 3, let size = try playlist.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 8_000_000 else { throw HLS.Problem.invalid }
        let plan = try HLS.parse(Data(contentsOf: playlist), base: base)
        switch plan {
        case .variant(let url):
            let (temp, final) = try await fetch(url, session)
            defer { try? FileManager.default.removeItem(at: temp) }
            return try await save(temp, base: final, session: session, progress: progress, depth: depth + 1)
        case .recording(let initial, let segments):
            let output = try WorkFiles.new(name: initial == nil ? "source.ts" : "source.mp4")
            do {
                try Data().write(to: output)
                let writer = try FileHandle(forWritingTo: output)
                defer { try? writer.close() }
                let parts = [initial].compactMap { $0 } + segments
                for (i, part) in parts.enumerated() {
                    try Task.checkCancellation()
                    await progress("Загрузка HLS · \(i + 1) из \(parts.count)")
                    let (temp, _) = try await fetch(part, session)
                    defer { try? FileManager.default.removeItem(at: temp) }
                    try HLS.append(temp, to: writer, fragmented: initial != nil, initialization: i == 0)
                }
                try writer.synchronize()
                try Task.checkCancellation()
                return output
            } catch {
                WorkFiles.remove(output)
                throw error
            }
        }
    }

    private static func fetch(_ url: URL, _ session: URLSession) async throws -> (URL, URL) {
        let (file, response) = try await session.download(from: url, delegate: HTTPSRedirects())
        do {
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, let final = http.url else { throw VideoLink.Problem.invalid }
            guard http.statusCode == 200 else { throw VideoLink.Problem.http(http.statusCode) }
            return (file, try VideoLink.parse(final.absoluteString))
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}

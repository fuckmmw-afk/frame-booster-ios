import Foundation

/// A complete, unencrypted HLS recording with one continuous timeline.
public enum HLS {
    public enum Problem: LocalizedError {
        case encrypted, live, unsupported, invalid, segment
        public var errorDescription: String? {
            switch self {
            case .encrypted: return "Поток защищён. Для обработки нужна открытая запись."
            case .live: return "Плейлист ещё не завершён. Прямые эфиры не поддерживаются."
            case .unsupported: return "Нужна непрерывная запись с общими сегментами для видео и звука, без диапазонов байтов."
            case .invalid: return "Некорректный или слишком большой плейлист M3U8."
            case .segment: return "Сервер не вернул ожидаемый сегмент видео. Возможно, ссылка устарела."
            }
        }
    }

    case variant(URL)
    case recording(initial: URL?, segments: [URL])

    public static func parse(_ data: Data, base: URL) throws -> HLS {
        guard data.count <= 8_000_000, let text = String(data: data, encoding: .utf8) else { throw Problem.invalid }
        let lines = text.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first == "#EXTM3U" else { throw Problem.invalid }
        var best: (rate: Int, url: URL)?
        var pending: Int?
        var initial: URL?
        var segments = [URL]()
        var duration = false
        var ended = false
        for line in lines where !line.isEmpty {
            if line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-SESSION-KEY:") {
                guard line == "#EXT-X-KEY:METHOD=NONE" else { throw Problem.encrypted }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") || line == "#EXT-X-DISCONTINUITY" ||
                        line.hasPrefix("#EXT-X-GAP") || line.hasPrefix("#EXT-X-I-FRAMES-ONLY") ||
                        (line.hasPrefix("#EXT-X-MEDIA:") && line.contains("TYPE=AUDIO") && line.contains("URI=")) {
                throw Problem.unsupported
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                guard pending == nil, let value = attribute("BANDWIDTH", in: line), let rate = Int(value), rate > 0 else { throw Problem.invalid }
                pending = rate
            } else if line.hasPrefix("#EXT-X-MAP:") {
                guard initial == nil, segments.isEmpty, !line.contains("BYTERANGE="),
                      let uri = attribute("URI", in: line) else { throw Problem.unsupported }
                initial = try VideoLink.parse(uri, relativeTo: base)
            } else if line.hasPrefix("#EXTINF:") {
                guard !duration else { throw Problem.invalid }
                duration = true
            } else if line == "#EXT-X-ENDLIST" {
                ended = true
            } else if !line.hasPrefix("#") {
                let url = try VideoLink.parse(line, relativeTo: base)
                if let rate = pending {
                    if rate > (best?.rate ?? 0) { best = (rate, url) }
                    pending = nil
                } else {
                    guard duration, !ended, segments.count < 50_000 else { throw Problem.invalid }
                    segments.append(url)
                    duration = false
                }
            }
        }
        guard pending == nil, !duration else { throw Problem.invalid }
        if let best {
            guard segments.isEmpty, initial == nil else { throw Problem.invalid }
            return .variant(best.url)
        }
        guard ended else { throw Problem.live }
        guard !segments.isEmpty else { throw Problem.invalid }
        return .recording(initial: initial, segments: segments)
    }

    private static func attribute(_ name: String, in line: String) -> String? {
        var quoted = false
        let fields = line.drop(while: { $0 != ":" }).dropFirst().split { c in
            if c == "\"" { quoted.toggle() }
            return c == "," && !quoted
        }
        guard let field = fields.first(where: { $0.hasPrefix(name + "=") }) else { return nil }
        return String(field.dropFirst(name.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    public static func append(_ input: URL, to output: FileHandle, fragmented: Bool, initialization: Bool) throws {
        let handle = try FileHandle(forReadingFrom: input)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 376) ?? Data()
        guard prefix.count >= 8 else { throw Problem.segment }
        if fragmented {
            let box = String(decoding: prefix[4..<8], as: UTF8.self)
            let accepted = initialization ? ["ftyp", "moov"] : ["styp", "sidx", "moof", "emsg", "prft"]
            guard accepted.contains(box) else { throw Problem.segment }
        } else {
            guard prefix.count >= 189, prefix[0] == 0x47, prefix[188] == 0x47 else { throw Problem.segment }
        }
        try output.write(contentsOf: prefix)
        while let chunk = try handle.read(upToCount: 512 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
        }
    }
}

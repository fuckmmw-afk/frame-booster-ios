import AVFoundation
import Foundation

/// Состояние обработки фильма. Сохраняется после каждого сегмента, поэтому работу можно продолжить
/// после закрытия, вылета или перезагрузки iPhone. Пути хранятся относительно рабочей папки.
struct FilmJob: Codable {
    struct Segment: Codable, Equatable {
        let file: String
        let firstIndex: Int64
        let frames: Int
    }

    var sourceFile: String
    var sourceName: String
    var folder: String
    var options: ConvertOptions
    var segmentFrames: Int
    var totalFrames: Int
    var originValue: Int64?
    var originTimescale: Int32?
    var segments: [Segment] = []
    var reachedEnd = false
    var resultFile: String?
    var workSeconds = 0.0
    var peakMemory = 0
    var cuts = 0

    var origin: CMTime? {
        guard let originValue, let originTimescale else { return nil }
        return CMTime(value: originValue, timescale: originTimescale)
    }
    var framesDone: Int { segments.reduce(0) { $0 + $1.frames } }
    var nextIndex: Int64 { Int64(framesDone) }
    var fraction: Double { min(Double(framesDone) / Double(max(totalFrames, 1)), 1) }
    var sourceURL: URL { WorkFiles.folder.appendingPathComponent(sourceFile) }
    var folderURL: URL { WorkFiles.folder.appendingPathComponent(folder, isDirectory: true) }
    func url(_ segment: Segment) -> URL { folderURL.appendingPathComponent(segment.file) }

    static func relative(_ url: URL) -> String {
        url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
    }

    // MARK: - Хранение. Прогресс лежит в папке самого фильма.

    private static func file(_ folder: String) -> URL { WorkFiles.folder.appendingPathComponent(folder).appendingPathComponent("job.json") }

    func save() throws {
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file(folder), options: .atomic)
    }

    /// Читает прогресс и убирает из папки всё, что в него не вошло.
    static func load(folder: String) -> FilmJob? {
        guard let data = try? Data(contentsOf: file(folder)), var job = try? JSONDecoder().decode(FilmJob.self, from: data) else { return nil }
        job.folder = folder
        guard FileManager.default.fileExists(atPath: job.sourceURL.path) else { return nil }
        if let result = job.resultFile, !FileManager.default.fileExists(atPath: job.folderURL.appendingPathComponent(result).path) { job.resultFile = nil }
        if job.resultFile == nil {
            // Берём только непрерывную цепочку сегментов, которые действительно лежат на диске.
            var next: Int64 = 0
            let valid = job.segments.prefix { segment in
                guard segment.firstIndex == next, FileManager.default.fileExists(atPath: job.url(segment).path) else { return false }
                next += Int64(segment.frames)
                return true
            }
            if valid.count != job.segments.count { job.segments = Array(valid); job.reachedEnd = false }
        }
        let known = Set(["job.json"] + job.segments.map(\.file) + [job.resultFile].compactMap { $0 })
        for item in (try? FileManager.default.contentsOfDirectory(atPath: job.folderURL.path)) ?? [] where !known.contains(item) {
            try? FileManager.default.removeItem(at: job.folderURL.appendingPathComponent(item))
        }
        return job
    }

    static func delete(folder: String) {
        try? FileManager.default.removeItem(at: WorkFiles.folder.appendingPathComponent(folder))
    }
}

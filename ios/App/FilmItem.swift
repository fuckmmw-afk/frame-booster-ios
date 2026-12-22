import AVFoundation
import UIKit

/// Один фильм библиотеки. Всё его хозяйство лежит в папке `Work/<id>/`: item.json, исходник, обложка и папка `Film` с прогрессом и результатом.
struct FilmItem: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var added = Date()
    /// Имя файла исходника в папке фильма.
    var file: String
    /// Есть, когда файл подготовлен и прочитан.
    var source: SourceVideo?
    /// Почему файл не удалось подготовить.
    var failure: String?
    var warning: String?
    /// С этими настройками фильм встал в очередь.
    var options: ConvertOptions?
    /// Чем закончилась последняя обработка, если неудачно.
    var error: String?

    static func == (a: FilmItem, b: FilmItem) -> Bool {
        a.id == b.id && a.name == b.name && a.file == b.file && a.source?.url == b.source?.url && a.failure == b.failure
            && a.warning == b.warning && a.options == b.options && a.error == b.error
    }

    var folder: URL { WorkFiles.folder.appendingPathComponent(id, isDirectory: true) }
    var fileURL: URL { folder.appendingPathComponent(file) }
    var posterURL: URL { folder.appendingPathComponent("poster.jpg") }
    var jobFolder: String { id + "/Film" }
    var title: String { (name as NSString).deletingPathExtension }

    // MARK: - Хранение

    func save() {
        do { try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("item.json"), options: .atomic) }
        catch { RunLog.shared.add("Библиотека: не удалось сохранить \(name): \(error.localizedDescription)") }
    }

    func delete() { try? FileManager.default.removeItem(at: folder) }

    static func loadAll() -> [FilmItem] {
        migrate()
        // Папка версии 0.1.0.
        try? FileManager.default.removeItem(at: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Work"))
        var items: [FilmItem] = []
        for id in (try? FileManager.default.contentsOfDirectory(atPath: WorkFiles.folder.path)) ?? [] {
            let folder = WorkFiles.folder.appendingPathComponent(id, isDirectory: true)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("item.json")),
                  var item = try? JSONDecoder().decode(FilmItem.self, from: data), item.id == id,
                  FileManager.default.fileExists(atPath: item.fileURL.path) else {
                try? FileManager.default.removeItem(at: folder)   // хвост прерванного импорта или теста
                continue
            }
            // Путь к папке приложения меняется после переустановки.
            let url = item.fileURL
            item.source?.url = url
            let known: Set<String> = ["item.json", "poster.jpg", "Film", item.file]
            for extra in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !known.contains(extra) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(extra))
            }
            items.append(item)
        }
        return items.sorted { $0.added > $1.added }
    }

    /// До 0.4.0 фильм был один: `Work/job.json`, рядом папка сегментов и папка исходника.
    private static func migrate() {
        let old = WorkFiles.folder.appendingPathComponent("job.json")
        guard let data = try? Data(contentsOf: old) else { return }
        defer { try? FileManager.default.removeItem(at: old) }
        guard var job = try? JSONDecoder().decode(FilmJob.self, from: data), FileManager.default.fileExists(atPath: job.sourceURL.path) else { return }
        let item = FilmItem(id: job.sourceURL.deletingLastPathComponent().lastPathComponent, name: job.sourceName, file: job.sourceURL.lastPathComponent)
        do {
            try FileManager.default.moveItem(at: job.folderURL, to: WorkFiles.folder.appendingPathComponent(item.jobFolder))
            job.folder = item.jobFolder
            try job.save()
            RunLog.shared.add("Библиотека: перенесён фильм \(job.sourceName) из прошлой версии")
        } catch { RunLog.shared.add("Библиотека: прогресс \(job.sourceName) не перенесён: \(error.localizedDescription)") }
        item.save()
    }

    func makePoster() async {
        guard let source else { return }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source.url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        generator.dynamicRangePolicy = .forceSDR
        let time = CMTime(seconds: source.duration * 0.15, preferredTimescale: 600)
        guard let image = try? await generator.image(at: time).image else { return }
        try? UIImage(cgImage: image).jpegData(compressionQuality: 0.8)?.write(to: posterURL, options: .atomic)
    }
}

import Observation
import Photos
import SwiftUI

@MainActor @Observable
final class AppModel {
    enum Phase {
        case empty
        case importing(Double?)
        case ready
        case processing
        case done(ConvertResult)
    }

    var phase = Phase.empty
    private(set) var source: SourceVideo?
    var progress = ConvertProgress()
    var thermal = ProcessInfo.processInfo.thermalState
    var startTime = 0.0
    var alert: String?
    var savedToPhotos = false
    var saving = false

    // Настройки
    var fps: Int { didSet { store.set(fps, forKey: "fps") } }
    var quality: Bool { didSet { store.set(quality, forKey: "quality") } }
    var autoBitrate: Bool { didSet { store.set(autoBitrate, forKey: "autoBitrate") } }
    var megabits: Double { didSet { store.set(megabits, forKey: "megabits") } }
    var testLength: Double { didSet { store.set(testLength, forKey: "testLength") } }
    var recycleEvery: Double { didSet { store.set(recycleEvery, forKey: "recycleEvery") } }
    var keepAwake: Bool { didSet { store.set(keepAwake, forKey: "keepAwake") } }

    @ObservationIgnored private let store = UserDefaults.standard
    @ObservationIgnored private var converter: ClipConverter?

    init() {
        store.register(defaults: ["fps": 120, "quality": true, "autoBitrate": true, "megabits": 40.0,
                                  "testLength": 30.0, "recycleEvery": 1200.0, "keepAwake": true])
        fps = store.integer(forKey: "fps")
        quality = store.bool(forKey: "quality")
        autoBitrate = store.bool(forKey: "autoBitrate")
        megabits = store.double(forKey: "megabits")
        testLength = store.double(forKey: "testLength")
        recycleEvery = store.double(forKey: "recycleEvery")
        keepAwake = store.bool(forKey: "keepAwake")
    }

    var problem: String? { source?.problem(targetFPS: fps) }

    // MARK: - Импорт

    func imported(_ result: Result<(url: URL, name: String), Error>) {
        switch result {
        case .failure(let error):
            phase = source == nil ? .empty : .ready
            alert = "Не удалось получить видео: \(error.localizedDescription)"
        case .success(let file):
            Task {
                do {
                    let video = try await SourceVideo.load(url: file.url, name: file.name)
                    dropResult()
                    WorkFiles.remove(source?.url)
                    source = video
                    startTime = 0
                    phase = .ready
                } catch {
                    WorkFiles.remove(file.url)
                    phase = source == nil ? .empty : .ready
                    alert = error.localizedDescription
                }
            }
        }
    }

    private func dropResult() {
        if case .done(let result) = phase { WorkFiles.remove(result.url) }
    }

    // MARK: - Обработка

    func runTest() {
        guard let source, problem == nil else { return }
        let output: URL
        do {
            let base = (source.name as NSString).deletingPathExtension
            output = try WorkFiles.new(name: "\(base)_\(fps)fps_тест.mov")
        } catch { alert = error.localizedDescription; return }

        let options = ConvertOptions(fps: fps, quality: quality,
                                     bitrate: autoBitrate ? nil : Int(megabits * 1_000_000),
                                     recycleEvery: Int(recycleEvery))
        let converter = ClipConverter(source: source, start: startTime, length: testLength, options: options, output: output) { [weak self] p in
            Task { @MainActor in
                self?.progress = p
                self?.thermal = ProcessInfo.processInfo.thermalState
            }
        }
        self.converter = converter
        progress = ConvertProgress()
        savedToPhotos = false
        phase = .processing
        UIApplication.shared.isIdleTimerDisabled = keepAwake

        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) { try await converter.run() }.value
                phase = .done(result)
            } catch {
                phase = .ready
                WorkFiles.remove(output)
                if !(error is CancellationError) {
                    alert = error.localizedDescription + "\n\nПодробности: Настройки → Журнал."
                }
            }
            self.converter = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func cancel() { converter?.cancel() }

    func backToSource() {
        dropResult()
        phase = .ready
    }

    // MARK: - Сохранение

    func saveToPhotos(_ url: URL) {
        saving = true
        Task {
            defer { saving = false }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                alert = "Нет доступа к Фото. Включите его: Настройки iPhone → Smooth → Фото."
                return
            }
            do {
                try await Self.addToLibrary(url)
                savedToPhotos = true
            } catch { alert = "Фото не приняли файл: \(error.localizedDescription)" }
        }
    }

    nonisolated private static func addToLibrary(_ url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
        }
    }
}

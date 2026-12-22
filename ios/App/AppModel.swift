import Observation
import Photos
import SmoothCore
import SwiftUI

@MainActor @Observable
final class AppModel {
    enum Phase {
        case empty
        case importing(Double?)
        case ready
        case processing
        case film
        /// Есть незаконченный фильм, ждём решения.
        case unfinished(FilmJob)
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

    var filmStatus = FilmStatus()
    var filmState = WorkControl.State.running
    var filmPaused = false
    private(set) var isFilmResult = false
    private(set) var filmJob: FilmJob?
    private(set) var isFilmRunning = false
    var player: FilmPlayer?

    // Настройки
    /// 0 — как в исходнике.
    var shortSide: Int { didSet { store.set(shortSide, forKey: "shortSide") } }
    var bitrateQuality: Double { didSet { store.set(bitrateQuality, forKey: "bitrateQuality") } }
    var detectCuts: Bool { didSet { store.set(detectCuts, forKey: "detectCuts") } }
    var cutThreshold: Double { didSet { store.set(cutThreshold, forKey: "cutThreshold") } }
    var segmentSeconds: Double { didSet { store.set(segmentSeconds, forKey: "segmentSeconds") } }
    var fps: Int { didSet { store.set(fps, forKey: "fps") } }
    var quality: Bool { didSet { store.set(quality, forKey: "quality") } }
    var autoBitrate: Bool { didSet { store.set(autoBitrate, forKey: "autoBitrate") } }
    var megabits: Double { didSet { store.set(megabits, forKey: "megabits") } }
    var testLength: Double { didSet { store.set(testLength, forKey: "testLength") } }
    var recycleEvery: Double { didSet { store.set(recycleEvery, forKey: "recycleEvery") } }
    var keepAwake: Bool { didSet { store.set(keepAwake, forKey: "keepAwake") } }

    @ObservationIgnored private let store = UserDefaults.standard
    @ObservationIgnored private var converter: ClipConverter?
    @ObservationIgnored private var film: FilmRunner?

    init() {
        store.register(defaults: ["fps": 120, "quality": true, "autoBitrate": true, "megabits": 40.0,
                                  "testLength": 30.0, "recycleEvery": 1200.0, "keepAwake": true,
                                  "shortSide": 0, "bitrateQuality": 1.0, "detectCuts": true, "cutThreshold": 0.45, "segmentSeconds": 20.0])
        fps = store.integer(forKey: "fps")
        quality = store.bool(forKey: "quality")
        autoBitrate = store.bool(forKey: "autoBitrate")
        megabits = store.double(forKey: "megabits")
        testLength = store.double(forKey: "testLength")
        recycleEvery = store.double(forKey: "recycleEvery")
        keepAwake = store.bool(forKey: "keepAwake")
        shortSide = store.integer(forKey: "shortSide")
        bitrateQuality = store.double(forKey: "bitrateQuality")
        detectCuts = store.bool(forKey: "detectCuts")
        cutThreshold = store.double(forKey: "cutThreshold")
        segmentSeconds = store.double(forKey: "segmentSeconds")
        FilmJob.cleanUp()
        if let job = FilmJob.load() { restore(job) }
    }

    var problem: String? { source?.problem(targetFPS: fps, shortSide: shortSide == 0 ? nil : shortSide) }

    private var options: ConvertOptions {
        ConvertOptions(fps: fps, quality: quality, bitrate: autoBitrate ? nil : Int(megabits * 1_000_000), bitrateQuality: bitrateQuality,
                       shortSide: shortSide == 0 ? nil : shortSide, detectCuts: detectCuts, cutThreshold: cutThreshold,
                       recycleEvery: Int(recycleEvery))
    }

    // MARK: - Прогноз

    struct Estimate {
        /// nil, пока нет ни одного теста.
        let seconds: Double?
        /// Тест был именно с такими настройками, а не с другим размером кадра.
        let exact: Bool
        let bytes: Int
    }

    var estimate: Estimate? {
        guard let source else { return nil }
        let size = processingSize(width: source.width, height: source.height, shortSide: shortSide == 0 ? nil : shortSide)
        let bitrate = autoBitrate ? automaticBitrate(width: size.width, height: size.height, fps: fps, quality: bitrateQuality) : Int(megabits * 1_000_000)
        let speeds = store.dictionary(forKey: "speeds") as? [String: Double] ?? [:]
        let mode = quality ? "q" : "f", pixels = size.width * size.height
        var perPair = speeds["\(mode)-\(pixels)"]
        let exact = perPair != nil
        if perPair == nil {
            // Другой размер: считаем, что время растёт вместе с числом пикселей.
            let known = speeds.compactMap { key, value -> (Int, Double)? in
                let parts = key.split(separator: "-")
                guard parts.count == 2, parts[0] == mode, let p = Int(parts[1]) else { return nil }
                return (p, value)
            }
            if let near = known.min(by: { abs($0.0 - pixels) < abs($1.0 - pixels) }) { perPair = near.1 * Double(pixels) / Double(near.0) }
        }
        return Estimate(seconds: perPair.map { $0 / 1000 * source.duration * source.averageFPS }, exact: exact,
                        bytes: Int(Double(bitrate) / 8 * source.duration))
    }

    private func remember(_ result: ConvertResult, source: SourceVideo, options: ConvertOptions) {
        guard result.millisecondsPerPair > 0 else { return }
        let size = processingSize(width: source.width, height: source.height, shortSide: options.shortSide)
        var speeds = store.dictionary(forKey: "speeds") as? [String: Double] ?? [:]
        speeds["\(options.quality ? "q" : "f")-\(size.width * size.height)"] = result.millisecondsPerPair
        store.set(speeds, forKey: "speeds")
    }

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
                    RunLog.shared.add("Открыто \(video.name): определено \(video.rateText), в заголовке \(String(format: "%.3f", video.averageFPS))")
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
        guard case .done(let result) = phase else { return }
        if isFilmResult { FilmJob.delete() } else { WorkFiles.remove(result.url) }
        isFilmResult = false
    }

    // MARK: - Фильм

    func startFilm() {
        guard let source, problem == nil else { return }
        do {
            FilmJob.delete()
            let folder = "Film-" + UUID().uuidString
            let job = FilmJob(sourceFile: FilmJob.relative(source.url), sourceName: source.name, folder: folder, options: options,
                              segmentFrames: max(5, Int(segmentSeconds)) * fps,
                              totalFrames: Int((source.duration * Double(fps)).rounded(.up)))
            try job.save()
            runFilm(job, source: source)
        } catch { alert = error.localizedDescription }
    }

    func resumeFilm() {
        guard case .unfinished(let job) = phase else { return }
        Task {
            do {
                let video: SourceVideo
                if let source { video = source } else { video = try await SourceVideo.load(url: job.sourceURL, name: job.sourceName) }
                source = video
                runFilm(job, source: video)
            } catch { alert = error.localizedDescription }
        }
    }

    func discardFilm() {
        FilmJob.delete()
        phase = source == nil ? .empty : .ready
        if source == nil { WorkFiles.removeAll() }
    }

    private func restore(_ job: FilmJob) {
        guard let result = job.result else { phase = .unfinished(job); return }
        phase = .importing(nil)
        Task {
            do {
                source = try await SourceVideo.load(url: job.sourceURL, name: job.sourceName)
                fps = job.options.fps
                isFilmResult = true
                filmJob = job
                phase = .done(result)
            } catch {
                phase = .unfinished(job)
                alert = error.localizedDescription
            }
        }
    }

    private func runFilm(_ job: FilmJob, source: SourceVideo) {
        let background = BackgroundWork()
        let runner = FilmRunner(job: job, source: source, environment: background) { [weak self] status in
            background.report(status)
            Task { @MainActor in self?.filmStatus = status }
        } onJob: { [weak self] job in
            Task { @MainActor in
                self?.filmJob = job
                self?.player?.update(job)
            }
        }
        filmJob = job
        isFilmRunning = true
        film = runner
        filmStatus = FilmStatus(framesDone: job.framesDone, totalFrames: job.totalFrames)
        filmPaused = false
        savedToPhotos = false
        fps = job.options.fps
        phase = .film
        UIApplication.shared.isIdleTimerDisabled = keepAwake
        background.start(title: source.name)

        // Нагрев и паузы меняются и тогда, когда кадры не идут.
        let watcher = Task { [weak self] in
            while !Task.isCancelled {
                self?.filmState = runner.control.state
                self?.thermal = ProcessInfo.processInfo.thermalState
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) { try await runner.run() }.value
                background.finish(success: true)
                isFilmResult = true
                phase = .done(result)
            } catch {
                background.finish(success: false)
                phase = .unfinished(FilmJob.load() ?? runner.job)
                if !(error is CancellationError) {
                    RunLog.shared.add("ОШИБКА: \(error.localizedDescription)")
                    alert = error.localizedDescription
                }
            }
            watcher.cancel()
            film = nil
            isFilmRunning = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func togglePause() {
        filmPaused.toggle()
        film?.control.isPaused = filmPaused
        UIApplication.shared.isIdleTimerDisabled = keepAwake && !filmPaused
    }

    func stopFilm() { film?.stop() }

    // MARK: - Просмотр

    var canWatch: Bool { (filmJob?.framesDone ?? 0) > 0 }

    func watch() {
        guard let source, let filmJob, filmJob.framesDone > 0 else { return }
        player = FilmPlayer(source: source, job: filmJob)
    }

    /// Незаконченный фильм с прошлого запуска: исходник ещё не прочитан.
    func watchUnfinished(_ job: FilmJob) {
        Task {
            do {
                if source == nil { source = try await SourceVideo.load(url: job.sourceURL, name: job.sourceName) }
                filmJob = job
                watch()
            } catch { alert = error.localizedDescription }
        }
    }

    // MARK: - Обработка

    func runTest() {
        guard let source, problem == nil else { return }
        let output: URL
        do {
            let base = (source.name as NSString).deletingPathExtension
            output = try WorkFiles.new(name: "\(base)_\(fps)fps_тест.mov")
        } catch { alert = error.localizedDescription; return }

        let options = options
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
                remember(result, source: source, options: options)
                isFilmResult = false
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

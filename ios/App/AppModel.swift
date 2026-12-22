import Observation
import Photos
import SmoothCore
import SwiftUI

@MainActor @Observable
final class AppModel {
    /// Что сейчас с фильмом. Порядок проверок — в `state(of:)`.
    enum State {
        case waiting, preparing(Double), failed(String)
        case ready
        case testing, tested(ConvertResult)
        case queued(Int), running
        case unfinished(FilmJob), done(ConvertResult)
    }
    struct Import: Identifiable { let id = UUID(); var name: String; var progress: Progress? }

    // Библиотека
    private(set) var items: [FilmItem] = []
    private(set) var jobs: [String: FilmJob] = [:]
    private(set) var imports: [Import] = []
    var path: [String] = []
    private(set) var preparing: String?
    private(set) var prepareFraction = 0.0

    // Очередь
    private(set) var queue: [String] = [] { didSet { store.set(queue, forKey: "queue") } }
    private(set) var runningID: String?
    var filmStatus = FilmStatus()
    var filmState = WorkControl.State.running
    var filmPaused = false
    private(set) var filmFPS = 120

    // Тест
    private(set) var testID: String?
    private(set) var testResult: (id: String, result: ConvertResult)?
    var progress = ConvertProgress()
    var startTime = 0.0

    var thermal = ProcessInfo.processInfo.thermalState
    var alert: String?
    private(set) var savedToPhotos: Set<URL> = []
    var saving = false
    var player: FilmPlayer?
    private(set) var playerID: String?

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
    var autoNext: Bool { didSet { store.set(autoNext, forKey: "autoNext") } }
    /// Множитель битрейта при перекодировании старых форматов.
    var importQuality: Double { didSet { store.set(importQuality, forKey: "importQuality") } }

    @ObservationIgnored private let store = UserDefaults.standard
    @ObservationIgnored private var converter: ClipConverter?
    @ObservationIgnored private var film: FilmRunner?
    @ObservationIgnored private var preparer: MediaPreparer.Control?
    @ObservationIgnored private let screen = ScreenState()

    init() {
        store.register(defaults: ["fps": 120, "quality": true, "autoBitrate": true, "megabits": 40.0,
                                  "testLength": 30.0, "recycleEvery": 1200.0, "keepAwake": true,
                                  "shortSide": 0, "bitrateQuality": 1.0, "detectCuts": true, "cutThreshold": 0.45, "segmentSeconds": 20.0,
                                  "autoNext": true, "importQuality": 1.0])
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
        autoNext = store.bool(forKey: "autoNext")
        importQuality = store.double(forKey: "importQuality")

        items = FilmItem.loadAll()
        for item in items { jobs[item.id] = FilmJob.load(folder: item.jobFolder) }
        // Очередь после перезапуска ждёт кнопки: сразу греть телефон никто не просил.
        queue = (store.stringArray(forKey: "queue") ?? []).filter { id in jobs[id]?.result == nil && item(id)?.source != nil }
    }

    /// Первый показ экрана: до него UIApplication ещё нет.
    func start() {
        guard !started else { return }
        started = true
        prepareNext()
    }
    @ObservationIgnored private var started = false

    // MARK: - Библиотека

    func item(_ id: String) -> FilmItem? { items.first { $0.id == id } }

    private func change(_ id: String, _ edit: (inout FilmItem) -> Void) {
        guard let n = items.firstIndex(where: { $0.id == id }) else { return }
        edit(&items[n])
        items[n].save()
    }

    func state(of item: FilmItem) -> State {
        let id = item.id
        if runningID == id { return .running }
        if testID == id { return .testing }
        if let failure = item.failure { return .failed(failure) }
        if item.source == nil { return preparing == id ? .preparing(prepareFraction) : .waiting }
        if let testResult, testResult.id == id { return .tested(testResult.result) }
        if let place = queue.firstIndex(of: id) { return .queued(place + 1) }
        guard let job = jobs[id] else { return .ready }
        return job.result.map(State.done) ?? .unfinished(job)
    }

    var isBusy: Bool { runningID != nil || testID != nil }

    /// Файлы уже лежат в личных папках внутри `Work`.
    func add(_ url: URL, name: String) {
        let item = FilmItem(id: url.deletingLastPathComponent().lastPathComponent, name: name, file: url.lastPathComponent)
        item.save()
        items.insert(item, at: 0)
        if started { prepareNext() }
    }

    func addFiles(_ urls: [URL]) {
        var failed: [String] = []
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do { add(try WorkFiles.take(url), name: url.lastPathComponent) } catch {
                failed.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if !failed.isEmpty { alert = failed.joined(separator: "\n") }
    }

    /// Видео из Фото забираем по одному: из iCloud они могут скачиваться долго.
    func addPhotos(_ providers: [NSItemProvider]) {
        let rows = providers.map { Import(name: $0.suggestedName ?? "Видео из Фото") }
        imports += rows
        Task {
            var failed: [String] = []
            for (row, provider) in zip(rows, providers) {
                do {
                    let (url, name) = try await PhotoVideoPicker.load(provider) { progress in
                        Task { @MainActor in
                            guard let n = self.imports.firstIndex(where: { $0.id == row.id }) else { return }
                            self.imports[n].progress = progress
                        }
                    }
                    add(url, name: name)
                } catch { failed.append("\(row.name): \(error.localizedDescription)") }
                imports.removeAll { $0.id == row.id }
            }
            if !failed.isEmpty { alert = "Фото не отдали видео.\n" + failed.joined(separator: "\n") }
        }
    }

    func delete(_ id: String) {
        guard runningID != id, testID != id, let item = item(id) else { return }
        if preparing == id { preparer?.cancel() }
        queue.removeAll { $0 == id }
        if testResult?.id == id { dropTest() }
        path.removeAll { $0 == id }
        jobs[id] = nil
        items.removeAll { $0.id == id }
        item.delete()
        RunLog.shared.add("Удалён \(item.name)")
    }

    /// Удаляет готовое или незаконченное, сам фильм остаётся.
    func deleteResult(_ id: String) {
        guard runningID != id, let item = item(id) else { return }
        FilmJob.delete(folder: item.jobFolder)
        jobs[id] = nil
        queue.removeAll { $0 == id }
    }

    // MARK: - Подготовка файлов

    func retryPrepare(_ id: String) { change(id) { $0.failure = nil }; prepareNext() }

    private func prepareNext() {
        guard preparing == nil, let item = items.last(where: { $0.source == nil && $0.failure == nil }) else { return updateIdle() }
        let id = item.id, control = MediaPreparer.Control(), screen = screen
        control.hold = { screen.isBackground }
        control.onProgress = { [weak self] fraction in Task { @MainActor in if self?.preparing == id { self?.prepareFraction = fraction } } }
        preparing = id
        prepareFraction = 0
        preparer = control
        updateIdle()
        let quality = importQuality
        Task {
            let began = Date()
            var attempts = 0
            while true {
                let visits = screen.visits
                do {
                    let done = try await Task.detached(priority: .userInitiated) {
                        try await MediaPreparer.prepare(item.fileURL, name: item.name, quality: quality, control: control)
                    }.value
                    guard self.item(id) != nil else { break }   // удалили, пока готовили
                    change(id) { $0.file = done.source.url.lastPathComponent; $0.source = done.source; $0.warning = done.warning }
                    if done.replaced { try? FileManager.default.removeItem(at: item.fileURL) }
                    let source = done.source
                    RunLog.shared.add("Открыто \(item.name) за \(Date().timeIntervalSince(began).clock): \(done.summary); \(source.width)×\(source.height), определено \(source.rateText), в заголовке \(String(format: "%.3f", source.averageFPS))")
                    await self.item(id)?.makePoster()
                    change(id) { _ in }
                } catch {
                    if error is CancellationError || self.item(id) == nil { break }
                    // Свёрнутому приложению iPhone отключает кодировщик, это не ошибка файла.
                    if screen.visits != visits, attempts < 3 { attempts += 1; continue }
                    RunLog.shared.add("Не открыто \(item.name): \(error.localizedDescription)")
                    change(id) { $0.failure = error.localizedDescription }
                }
                break
            }
            preparing = nil
            preparer = nil
            prepareNext()
        }
    }

    func problem(_ source: SourceVideo) -> String? { source.problem(targetFPS: fps, shortSide: shortSide == 0 ? nil : shortSide) }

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

    func estimate(_ source: SourceVideo) -> Estimate {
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

    // MARK: - Очередь

    /// Фильмы, которые можно поставить в очередь одной кнопкой.
    var candidates: [FilmItem] {
        items.reversed().filter { item in
            guard let source = item.source else { return false }
            switch state(of: item) {
            case .ready: return problem(source) == nil
            case .unfinished: return true
            default: return false
            }
        }
    }

    func enqueue(_ ids: [String]) {
        for id in ids where !queue.contains(id) && item(id)?.source != nil {
            // Незаконченный фильм продолжается со своими прежними настройками.
            change(id) { $0.options = jobs[id]?.options ?? options; $0.error = nil }
            queue.append(id)
        }
        runAfterTest = testID != nil
        runNext()
    }

    @ObservationIgnored private var runAfterTest = false

    func dequeue(_ id: String) { if runningID != id { queue.removeAll { $0 == id } } }

    /// Начать с этого фильма, остальные подождут.
    func runFirst(_ id: String) {
        guard let place = queue.firstIndex(of: id), runningID == nil else { return }
        queue.move(fromOffsets: [place], toOffset: 0)
        runNext()
    }

    func runNext() {
        guard !isBusy, let id = queue.first else { return updateIdle() }
        guard let item = item(id), let source = item.source else { queue.removeFirst(); return runNext() }
        let options = item.options ?? options
        let job = jobs[id] ?? FilmJob(sourceFile: FilmJob.relative(source.url), sourceName: source.name, folder: item.jobFolder, options: options,
                                      segmentFrames: max(5, Int(segmentSeconds)) * options.fps,
                                      totalFrames: Int((source.duration * Double(options.fps)).rounded(.up)))
        do { try job.save() } catch {
            queue.removeFirst()
            alert = "\(item.title): \(error.localizedDescription)"
            return runNext()
        }
        run(job, id: id, source: source)
    }

    private func run(_ job: FilmJob, id: String, source: SourceVideo) {
        let background = BackgroundWork()
        let runner = FilmRunner(job: job, source: source, environment: background) { [weak self] status in
            background.report(status)
            Task { @MainActor in if self?.runningID == id { self?.filmStatus = status } }
        } onJob: { [weak self] job in
            Task { @MainActor in
                guard let self, self.runningID == id else { return }
                self.jobs[id] = job
                if self.playerID == id { self.player?.update(job) }
            }
        }
        jobs[id] = job
        runningID = id
        film = runner
        filmFPS = job.options.fps
        filmStatus = FilmStatus(framesDone: job.framesDone, totalFrames: job.totalFrames)
        filmPaused = false
        updateIdle()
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
            var goOn = autoNext
            do {
                _ = try await Task.detached(priority: .userInitiated) { try await runner.run() }.value
                background.finish(success: true)
                jobs[id] = runner.job
            } catch {
                background.finish(success: false)
                jobs[id] = FilmJob.load(folder: job.folder) ?? runner.job
                if error is CancellationError { goOn = nextAfterStop } else {
                    RunLog.shared.add("ОШИБКА: \(source.name): \(error.localizedDescription)")
                    change(id) { $0.error = error.localizedDescription }
                    alert = "\((source.name as NSString).deletingPathExtension): \(error.localizedDescription)"
                    if WorkFiles.freeSpace < 3_000_000_000 { goOn = false }   // следующему тоже не хватит
                }
            }
            if playerID == id, let job = jobs[id] { player?.update(job) }
            watcher.cancel()
            film = nil
            runningID = nil
            queue.removeAll { $0 == id }
            if goOn { runNext() } else { updateIdle() }
        }
    }

    func togglePause() {
        filmPaused.toggle()
        film?.control.isPaused = filmPaused
        updateIdle()
    }

    @ObservationIgnored private var nextAfterStop = false

    func stopFilm(andContinue: Bool) {
        nextAfterStop = andContinue
        film?.stop()
    }

    private func updateIdle() {
        let working = (runningID != nil && !filmPaused) || testID != nil || preparing != nil
        UIApplication.shared.isIdleTimerDisabled = keepAwake && working
    }

    // MARK: - Просмотр

    func watch(_ id: String) {
        guard let source = item(id)?.source, let job = jobs[id], job.framesDone > 0 else { return }
        playerID = id
        player = FilmPlayer(source: source, job: job)
    }

    /// Фильм в плеере прямо сейчас обрабатывается.
    var isPlayerFilmRunning: Bool { playerID != nil && playerID == runningID }

    // MARK: - Тест

    func runTest(_ id: String) {
        guard !isBusy, let source = item(id)?.source, problem(source) == nil else { return }
        dropTest()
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
        testID = id
        updateIdle()

        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) { try await converter.run() }.value
                remember(result, source: source, options: options)
                testResult = (id, result)
            } catch {
                WorkFiles.remove(output)
                if !(error is CancellationError) {
                    alert = error.localizedDescription + "\n\nПодробности: Настройки → Журнал."
                }
            }
            self.converter = nil
            testID = nil
            if runAfterTest { runAfterTest = false; runNext() } else { updateIdle() }
        }
    }

    func cancelTest() { converter?.cancel() }

    func dropTest() {
        WorkFiles.remove(testResult?.result.url)
        testResult = nil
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
                savedToPhotos.insert(url)
            } catch { alert = "Фото не приняли файл: \(error.localizedDescription)" }
        }
    }

    nonisolated private static func addToLibrary(_ url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
        }
    }
}

/// Свёрнуто ли приложение. Читается с рабочих потоков.
final class ScreenState: @unchecked Sendable {
    private let lock = NSLock()
    private var background = false
    private var count = 0
    var isBackground: Bool { lock.withLock { background } }
    /// Сколько раз приложение сворачивали.
    var visits: Int { lock.withLock { count } }

    @MainActor init() {
        let center = NotificationCenter.default
        _ = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.lock.withLock { self?.background = true; self?.count += 1 }
        }
        _ = center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.lock.withLock { self?.background = false }
        }
    }
}

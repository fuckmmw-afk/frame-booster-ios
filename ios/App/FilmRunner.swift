import AVFoundation
import SmoothCore

struct FilmStatus {
    enum Stage { case frames, joining }
    var stage = Stage.frames
    var framesDone = 0
    var totalFrames = 1
    var speed = 0.0
    var segment = 1
    var joinFraction = 0.0
    var footprint = 0
    var available = 0
    var fraction: Double {
        stage == .joining ? joinFraction : min(Double(framesDone) / Double(max(totalFrames, 1)), 1)
    }
    var eta: Double { speed > 0 && stage == .frames ? Double(max(totalFrames - framesDone, 0)) / speed : .infinity }
}

/// Что фильму нужно знать об окружении. На iPhone это следит за фоном, в тестах — заглушка.
protocol FilmEnvironment: AnyObject, Sendable {
    /// Ждёт, пока работать разрешено. Кадрам нужен экран, склейке хватает фонового времени.
    func waitUntilAllowed(joining: Bool) async throws
    func joiningStarted() async
    func segmentStarted(_ converter: ClipConverter)
    func segmentEnded()
    /// Ошибка вызвана уходом в фон, сегмент надо просто повторить.
    func isInterruption(_ error: Error) -> Bool
}

/// Обрабатывает фильм сегментами и склеивает их без перекодирования.
final class FilmRunner: @unchecked Sendable {
    private(set) var job: FilmJob
    private let source: SourceVideo
    private let environment: FilmEnvironment
    private let onStatus: @Sendable (FilmStatus) -> Void
    /// Готов новый сегмент или весь фильм.
    private let onJob: @Sendable (FilmJob) -> Void
    let control = WorkControl()

    private let lock = NSLock()
    private var cancelled = false
    private var converter: ClipConverter?

    init(job: FilmJob, source: SourceVideo, environment: FilmEnvironment, onStatus: @escaping @Sendable (FilmStatus) -> Void,
         onJob: @escaping @Sendable (FilmJob) -> Void = { _ in }) {
        self.job = job
        self.source = source
        self.environment = environment
        self.onStatus = onStatus
        self.onJob = onJob
    }

    /// Останавливает работу. Готовые сегменты остаются, текущий закрывается на сделанном кадре.
    func stop() {
        let converter = lock.withLock { cancelled = true; return self.converter }
        converter?.finishEarly()
    }
    private var isCancelled: Bool { lock.withLock { cancelled } }

    func run() async throws -> ConvertResult {
        let log = RunLog.shared
        log.add("══ Фильм \(job.sourceName): \(job.segments.isEmpty ? "старт" : "продолжаю с \(Int(job.fraction * 100))%"), свободно \(WorkFiles.freeSpace.megabytes)")
        let size = processingSize(width: source.width, height: source.height, shortSide: job.options.shortSide)
        log.add("\(source.width)×\(source.height) → \(size.width)×\(size.height), \(String(format: "%.3f", source.fps)) → \(job.options.fps) fps, \(job.options.quality ? "качество" : "быстро")")
        try FileManager.default.createDirectory(at: job.folderURL, withIntermediateDirectories: true)
        var attempts = 0
        while !job.reachedEnd {
            if isCancelled { throw CancellationError() }
            try await environment.waitUntilAllowed(joining: false)
            if isCancelled { throw CancellationError() }
            if WorkFiles.freeSpace < 3_000_000_000 {
                throw AppError("На iPhone осталось меньше 3 ГБ. Освободите место и нажмите «Продолжить»: готовое не пропадёт.")
            }
            do {
                try await runSegment()
                attempts = 0
            } catch {
                if isCancelled { throw CancellationError() }
                if environment.isInterruption(error) {
                    log.add("Сегмент прерван уходом в фон, повторю его")
                } else {
                    attempts += 1
                    if attempts >= 3 { throw error }
                    log.add("Сегмент не получился, попытка \(attempts + 1) из 3")
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
        if isCancelled { throw CancellationError() }
        return try await join()
    }

    private func runSegment() async throws {
        let first = job.nextIndex, base = job.framesDone, number = job.segments.count + 1
        let file = String(format: "seg-%05d.mov", number)
        let url = job.folderURL.appendingPathComponent(file)
        try? FileManager.default.removeItem(at: url)

        // Декодер начинаем на секунду раньше: нужен исходный кадр слева от первого слота.
        let start = max(0, (job.origin?.seconds ?? 0) + Double(first) / Double(job.options.fps) - 1)
        let total = job.totalFrames
        let converter = ClipConverter(
            source: source, start: first == 0 ? 0 : start, length: .greatestFiniteMagnitude, options: job.options, output: url,
            plan: ClipPlan(origin: job.origin, firstIndex: first, endIndex: first + Int64(job.segmentFrames), isSegment: true),
            control: control
        ) { [onStatus] p in
            onStatus(FilmStatus(framesDone: base + p.frame, totalFrames: total, speed: p.speed, segment: number,
                                footprint: p.footprint, available: p.available))
        }
        lock.withLock { self.converter = converter }
        environment.segmentStarted(converter)
        defer {
            environment.segmentEnded()
            lock.withLock { self.converter = nil }
        }
        if isCancelled { throw CancellationError() }
        let result = try await converter.run()
        if job.originValue == nil, result.frames > 0 {
            job.originValue = result.origin.value
            job.originTimescale = result.origin.timescale
        }
        if result.frames > 0 { job.segments.append(.init(file: file, firstIndex: first, frames: result.frames)) }
        job.reachedEnd = result.reachedEnd
        job.workSeconds += result.elapsed
        job.peakMemory = max(job.peakMemory, result.peakMemory)
        job.cuts += result.cuts
        if job.reachedEnd { job.totalFrames = job.framesDone }
        try job.save()
        onJob(job)
        if result.frames > 0 {
            RunLog.shared.add(String(format: "Сегмент %d: %d кадров за %.0f с (%.0f мс на пару), склеек %d, пик %@, %@, готово %.1f%%",
                                     number, result.frames, result.elapsed, result.millisecondsPerPair, result.cuts,
                                     result.peakMemory.megabytes, ProcessInfo.processInfo.thermalState.title, job.fraction * 100))
        }
    }

    private func join() async throws -> ConvertResult {
        guard let origin = job.origin, !job.segments.isEmpty else { throw AppError("В видео нет кадров.") }
        let base = (job.sourceName as NSString).deletingPathExtension
        let name = "\(base)_\(job.options.fps)fps.mov"
        let url = job.folderURL.appendingPathComponent(name)
        let used = job.segments.reduce(0) { $0 + SegmentJoiner.size(job.url($1)) }
        guard WorkFiles.freeSpace > used + 1_000_000_000 else {
            throw AppError("Все кадры готовы, но для склейки нужно ещё \((used + 1_000_000_000).megabytes), а свободно \(WorkFiles.freeSpace.megabytes). Освободите место и нажмите «Продолжить».")
        }
        var attempts = 0
        await environment.joiningStarted()
        while true {
            try await environment.waitUntilAllowed(joining: true)
            if isCancelled { throw CancellationError() }
            try? FileManager.default.removeItem(at: url)
            do {
                let began = Date()
                let joiner = SegmentJoiner(source: source, job: job, origin: origin, output: url, isCancelled: { [self] in isCancelled }) { [onStatus, job] fraction in
                    onStatus(FilmStatus(stage: .joining, framesDone: job.framesDone, totalFrames: job.framesDone, segment: job.segments.count,
                                        joinFraction: fraction, footprint: Memory.footprint, available: Memory.available))
                }
                try await joiner.run()
                RunLog.shared.add(String(format: "Склеено сегментов: %d за %.0f с, файл %@", job.segments.count, Date().timeIntervalSince(began), SegmentJoiner.size(url).megabytes))
                break
            } catch {
                try? FileManager.default.removeItem(at: url)
                if isCancelled || error is CancellationError { throw CancellationError() }
                if !environment.isInterruption(error) {
                    attempts += 1
                    if attempts >= 2 { throw error }
                }
                RunLog.shared.add("Склейка прервана: \(error.localizedDescription). Повторяю")
                try await Task.sleep(for: .seconds(1))
            }
        }
        job.resultFile = name
        try job.save()
        onJob(job)   // плеер переключится на готовый файл
        for segment in job.segments { try? FileManager.default.removeItem(at: job.url(segment)) }
        RunLog.shared.add("Фильм готов: \(job.framesDone) кадров за \(job.workSeconds.clock), склеек \(job.cuts)")
        return job.result!
    }
}

extension FilmJob {
    /// Готовый фильм; nil, пока он не склеен.
    var result: ConvertResult? {
        guard let resultFile, let origin else { return nil }
        let url = folderURL.appendingPathComponent(resultFile)
        return ConvertResult(url: url, sourceStart: origin.seconds, duration: Double(framesDone) / Double(options.fps),
                             frames: framesDone, elapsed: max(workSeconds, 0.1), peakMemory: peakMemory,
                             fileSize: SegmentJoiner.size(url), origin: origin, cuts: cuts)
    }
}

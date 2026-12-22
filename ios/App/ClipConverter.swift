import AVFoundation
import SmoothCore
import VideoToolbox

struct ConvertOptions {
    var fps = 120
    var quality = true
    /// бит/с; nil — рассчитать по размеру кадра.
    var bitrate: Int?
    /// Через сколько созданных кадров перезапускать сессию движка; 0 — только при нехватке памяти.
    var recycleEvery = 1200
}

struct ConvertProgress {
    var fraction = 0.0
    var frame = 0
    var totalFrames = 0
    var speed = 0.0
    var eta = Double.infinity
    var footprint = 0
    var available = 0
}

struct ConvertResult {
    let url: URL
    /// Время в исходнике, с которого начинается результат.
    let sourceStart: Double
    let duration: Double
    let frames: Int
    let elapsed: Double
    let peakMemory: Int
    let fileSize: Int
}

/// Обрабатывает отрезок видео: декодер → движок → кодировщик, каждый в своём потоке.
final class ClipConverter: @unchecked Sendable {
    private let source: SourceVideo
    private let range: CMTimeRange
    private let options: ConvertOptions
    private let output: URL
    private let onProgress: @Sendable (ConvertProgress) -> Void

    private let lock = NSLock()
    private var failure: Error?
    private var stopped = false
    private var sessionOrigin: CMTime?
    private var cancelQueues: (() -> Void)?

    init(source: SourceVideo, start: Double, length: Double, options: ConvertOptions, output: URL,
         onProgress: @escaping @Sendable (ConvertProgress) -> Void) {
        self.source = source
        let begin = max(0, min(start, source.duration - 1))
        range = CMTimeRange(start: CMTime(seconds: begin, preferredTimescale: 90_000),
                            duration: CMTime(seconds: min(length, source.duration - begin), preferredTimescale: 90_000))
        self.options = options
        self.output = output
        self.onProgress = onProgress
    }

    func cancel() { fail(CancellationError()) }

    private func fail(_ error: Error) {
        lock.lock()
        if failure == nil { failure = error }
        stopped = true
        let cancelQueues = self.cancelQueues
        lock.unlock()
        cancelQueues?()
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    private var origin: CMTime? {
        get { lock.lock(); defer { lock.unlock() }; return sessionOrigin }
        set { lock.lock(); sessionOrigin = newValue; lock.unlock() }
    }

    func run() async throws -> ConvertResult {
        let log = RunLog.shared
        let began = CACurrentMediaTime()
        let asset = AVURLAsset(url: source.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw AppError("В файле нет видеодорожки.") }
        let (transform, formats) = try await track.load(.preferredTransform, .formatDescriptions)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let metadata = (try? await asset.load(.metadata)) ?? []

        let plan = PipelinePlan(width: source.width, height: source.height, tenBit: source.tenBit, availableBytes: Memory.available)
        log.add("── \(source.name): \(source.codec) \(source.width)×\(source.height), \(String(format: "%.3f", source.fps)) → \(options.fps) fps, \(source.tenBit ? "10" : "8") бит\(source.hdr ? " HDR" : ""), \(options.quality ? "качество" : "быстро")")
        log.add("Отрезок \(range.start.seconds.clock) + \(Int(range.duration.seconds)) с; очереди \(plan.sourceFrames)/\(plan.outputFrames) кадров; доступно памяти \(Memory.available.megabytes); нагрев: \(ProcessInfo.processInfo.thermalState.title)")
        let engine = try FrameEngine(width: source.width, height: source.height, tenBit: source.tenBit,
                                     quality: options.quality, recycleEvery: options.recycleEvery)

        // Декодер. Аудио читается отдельным ридером, чтобы дорожки не блокировали друг друга.
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let decodeFormat = source.tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let videoOut = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: decodeFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        videoOut.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOut) else { throw AppError("Не удалось настроить декодер видео.") }
        reader.add(videoOut)

        // Кодировщик.
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        writer.metadata = metadata + [Self.fullFrameRateItem()]
        let timescale = FrameGrid.outputTimescale(fps: options.fps)
        writer.movieTimeScale = timescale
        let videoIn = try makeVideoInput(writer: writer, format: formats.first, engineFormat: engine.pixelFormat)
        videoIn.transform = transform
        videoIn.mediaTimeScale = timescale
        writer.add(videoIn)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: nil)
        let (audioReader, audioPairs) = try await makeAudio(asset: asset, tracks: audioTracks, writer: writer)

        guard reader.startReading() else { throw AppError("Декодер не запустился: \(reader.error.map(FrameEngine.describe) ?? "неизвестная ошибка")") }
        if let audioReader, !audioReader.startReading() {
            throw AppError("Не удалось прочитать звук: \(audioReader.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
        }
        guard writer.startWriting() else { throw AppError("Кодировщик не запустился: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")") }

        let decoded = BoundedQueue<SourceFrame>(capacity: plan.sourceFrames)
        let ready = BoundedQueue<(CVPixelBuffer, Int64)>(capacity: plan.outputFrames)
        let alreadyStopped = lock.withLock {
            cancelQueues = { decoded.cancel(); ready.cancel() }
            return stopped
        }
        if alreadyStopped { decoded.cancel(); ready.cancel() }

        let stats = Stats(total: Int((range.duration.seconds * Double(options.fps)).rounded(.up)), began: began)
        let group = DispatchGroup()
        spawn("decode", group) { try self.decode(reader, videoOut, engine, into: decoded) }
        spawn("engine", group) { try self.interpolate(engine, from: decoded, into: ready) }
        spawn("encode", group) { try self.encode(writer, videoIn, adaptor, from: ready, stats: stats) }
        for (out, input) in audioPairs {
            spawn("audio", group) { try self.copyAudio(writer, out, input) }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in group.notify(queue: .global()) { c.resume() } }

        let error = lock.withLock { cancelQueues = nil; return failure }
        if let error {
            reader.cancelReading(); audioReader?.cancelReading(); writer.cancelWriting()
            WorkFiles.remove(output)
            log.add(error is CancellationError ? "Отменено" : "ОШИБКА: \(error.localizedDescription)")
            throw error
        }
        guard let origin, stats.frames > 0 else { writer.cancelWriting(); throw AppError("В выбранном отрезке нет кадров.") }
        writer.endSession(atSourceTime: origin + CMTime(value: CMTimeValue(stats.frames), timescale: CMTimeScale(options.fps)))
        await writer.finishWriting()
        guard writer.status == .completed else {
            WorkFiles.remove(output)
            throw AppError("Файл не записался: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
        }

        let elapsed = CACurrentMediaTime() - began
        let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int) ?? 0
        log.add(String(format: "Готово: %d кадров за %.1f с (%.1f к/с), файл %@", stats.frames, elapsed, Double(stats.frames) / elapsed, size.megabytes))
        log.add(String(format: "Движок: %d пар, %.1f мс на пару, занят %.0f%% времени; перезапусков %d", engine.pairs,
                       engine.busySeconds / Double(max(engine.pairs, 1)) * 1000, engine.busySeconds / elapsed * 100, engine.recycles))
        log.add("Пик памяти \(stats.peak.megabytes); нагрев: \(ProcessInfo.processInfo.thermalState.title)")
        return ConvertResult(url: output, sourceStart: origin.seconds, duration: Double(stats.frames) / Double(options.fps),
                             frames: stats.frames, elapsed: elapsed, peakMemory: stats.peak, fileSize: size)
    }

    private func spawn(_ name: String, _ group: DispatchGroup, _ work: @escaping () throws -> Void) {
        group.enter()
        let thread = Thread { [self] in
            do { try work() } catch { fail(error) }
            group.leave()
        }
        thread.name = "smooth.\(name)"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 1 << 20
        thread.start()
    }

    // MARK: - Потоки

    private func decode(_ reader: AVAssetReader, _ out: AVAssetReaderTrackOutput, _ engine: FrameEngine,
                        into queue: BoundedQueue<SourceFrame>) throws {
        var timescale: Int32?
        var more = true
        while more && !isStopped {
            more = try autoreleasepool {
                guard let sample = out.copyNextSampleBuffer() else { return false }
                guard let image = CMSampleBufferGetImageBuffer(sample) else { return true }
                var time = CMSampleBufferGetPresentationTimeStamp(sample)
                // Сетка считает в целых числах, поэтому у всех меток должен быть один timescale.
                if let timescale, time.timescale != timescale {
                    time = CMTimeConvertScale(time, timescale: timescale, method: .roundHalfAwayFromZero)
                } else if timescale == nil { timescale = time.timescale }
                return queue.push(SourceFrame(buffer: try engine.prepare(image), time: time))
            }
        }
        if reader.status == .failed, !isStopped {
            throw AppError("Ошибка декодера: \(reader.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
        }
        queue.finish()
    }

    private func interpolate(_ engine: FrameEngine, from queue: BoundedQueue<SourceFrame>,
                             into ready: BoundedQueue<(CVPixelBuffer, Int64)>) throws {
        guard var a = queue.pop() else { ready.finish(); return }
        var grid = FrameGrid(fps: options.fps)
        grid.begin(at: a.time.value, timescale: a.time.timescale)
        let origin = a.time
        self.origin = origin
        let fps = CMTimeScale(options.fps)
        var lastGap = CMTime(seconds: 1 / max(source.fps, 1), preferredTimescale: a.time.timescale)

        while let b = queue.pop() {
            let keepGoing: Bool = try autoreleasepool {
                guard let slots = grid.advance(to: b.time.value) else { return true }
                let gap = b.time - a.time
                // Большая дыра в метках — это пауза в записи, а не движение: держим кадр A.
                let hold = gap.seconds > max(0.25, 4 / max(source.fps, 1))
                var phases: [Float] = [], times: [CMTime] = []
                if !hold {
                    for slot in slots {
                        if case .blend(let phase) = slot.content {
                            phases.append(phase)
                            times.append(origin + CMTime(value: slot.index, timescale: fps))
                        }
                    }
                }
                let made = phases.isEmpty ? [] : try engine.interpolate(a, b, phases: phases, times: times)
                var used = 0
                for slot in slots {
                    let buffer: CVPixelBuffer
                    switch slot.content {
                    case .first: buffer = a.buffer
                    case .second: buffer = hold ? a.buffer : b.buffer
                    case .blend:
                        if hold { buffer = a.buffer } else { buffer = made[used]; used += 1 }
                    }
                    guard ready.push((buffer, slot.index)) else { return false }
                }
                a = b
                lastGap = gap
                return true
            }
            if !keepGoing { return }
        }
        // Последний исходный кадр держится свою обычную длительность, но не дольше выбранного отрезка.
        let end = min(a.time + lastGap, max(range.end, a.time))
        let endValue = CMTimeConvertScale(end, timescale: a.time.timescale, method: .roundHalfAwayFromZero).value
        for slot in grid.finish(end: endValue) {
            guard ready.push((a.buffer, slot.index)) else { return }
        }
        ready.finish()
    }

    private func encode(_ writer: AVAssetWriter, _ input: AVAssetWriterInput, _ adaptor: AVAssetWriterInputPixelBufferAdaptor,
                        from queue: BoundedQueue<(CVPixelBuffer, Int64)>, stats: Stats) throws {
        var started = false
        while let (buffer, index) = queue.pop() {
            guard let origin else { throw AppError("Нет начальной метки времени.") }
            if !started {
                writer.startSession(atSourceTime: origin)
                started = true
                audioMayStart.signal()
            }
            guard try waitUntilReady(input, writer) else { return }
            let time = origin + CMTime(value: index, timescale: CMTimeScale(options.fps))
            try autoreleasepool {
                guard adaptor.append(buffer, withPresentationTime: time) else {
                    throw AppError("Кодировщик не принял кадр: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
                }
            }
            if let progress = stats.frameWritten() { onProgress(progress) }
        }
        input.markAsFinished()
        audioMayStart.signal()
    }

    private let audioMayStart = DispatchSemaphore(value: 0)

    private func copyAudio(_ writer: AVAssetWriter, _ out: AVAssetReaderTrackOutput, _ input: AVAssetWriterInput) throws {
        while audioMayStart.wait(timeout: .now() + 0.2) == .timedOut { if isStopped { return } }
        audioMayStart.signal()   // пропускаем следующую аудиодорожку
        var more = true
        while more {
            guard try waitUntilReady(input, writer) else { return }
            more = try autoreleasepool {
                guard let sample = out.copyNextSampleBuffer() else { return false }
                if CMSampleBufferGetNumSamples(sample) == 0 { return true }
                guard input.append(sample) else {
                    throw AppError("Звук не записался: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
                }
                return true
            }
        }
        input.markAsFinished()
    }

    private func waitUntilReady(_ input: AVAssetWriterInput, _ writer: AVAssetWriter) throws -> Bool {
        while !input.isReadyForMoreMediaData {
            if isStopped { return false }
            guard writer.status == .writing else {
                throw AppError("Кодировщик остановился: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
            }
            usleep(1000)
        }
        return !isStopped
    }

    // MARK: - Настройка дорожек

    private func makeVideoInput(writer: AVAssetWriter, format: CMFormatDescription?, engineFormat: OSType) throws -> AVAssetWriterInput {
        let bitrate = options.bitrate ?? automaticBitrate(width: source.width, height: source.height, fps: options.fps)
        let tenBit = source.tenBit
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: source.width,
            AVVideoHeightKey: source.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: options.fps,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoProfileLevelKey: (tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String,
            ] as [String: Any],
        ]
        let ext = format.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] } ?? [:]
        func addIfAccepted(_ key: String, _ value: Any) {
            var trial = settings
            trial[key] = value
            if writer.canApply(outputSettings: trial, forMediaType: .video) { settings = trial }
        }
        if let p = ext[kCVImageBufferColorPrimariesKey as String], let t = ext[kCVImageBufferTransferFunctionKey as String],
           let m = ext[kCVImageBufferYCbCrMatrixKey as String] {
            addIfAccepted(AVVideoColorPropertiesKey, [AVVideoColorPrimariesKey: p, AVVideoTransferFunctionKey: t, AVVideoYCbCrMatrixKey: m])
        }
        if let ratio = ext[kCVImageBufferPixelAspectRatioKey as String] as? [String: Any],
           let h = ratio[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String],
           let v = ratio[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String] {
            addIfAccepted(AVVideoPixelAspectRatioKey, [AVVideoPixelAspectRatioHorizontalSpacingKey: h, AVVideoPixelAspectRatioVerticalSpacingKey: v])
        }
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw AppError("Кодировщик HEVC не принял \(source.width)×\(source.height) при \(options.fps) fps.")
        }
        RunLog.shared.add("HEVC \(tenBit ? "Main10" : "Main"), \(bitrate / 1_000_000) Мбит/с")
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw AppError("Не удалось создать видеодорожку.") }
        return input
    }

    private func makeAudio(asset: AVAsset, tracks: [AVAssetTrack], writer: AVAssetWriter) async throws
        -> (AVAssetReader?, [(AVAssetReaderTrackOutput, AVAssetWriterInput)]) {
        guard !tracks.isEmpty else { return (nil, []) }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        var pairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for (n, track) in tracks.enumerated() {
            let (formats, language, tag, enabled) = try await track.load(.formatDescriptions, .languageCode, .extendedLanguageTag, .isEnabled)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: formats.first)
            input.expectsMediaDataInRealTime = false
            input.languageCode = language
            input.extendedLanguageTag = tag
            input.marksOutputTrackAsEnabled = enabled
            guard reader.canAdd(out), writer.canAdd(input) else {
                RunLog.shared.add("Звук \(n + 1): формат нельзя скопировать без перекодирования, дорожка пропущена")
                continue
            }
            reader.add(out); writer.add(input)
            pairs.append((out, input))
        }
        RunLog.shared.add("Звук: скопировано дорожек \(pairs.count) из \(tracks.count)")
        return pairs.isEmpty ? (nil, []) : (reader, pairs)
    }

    /// Без этой метки «Фото» проигрывает 120 fps как замедленную съёмку.
    private static func fullFrameRateItem() -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = AVMetadataKey.quickTimeMetadataKeyFullFrameRatePlaybackIntent.rawValue as NSString
        item.value = NSNumber(value: 1)
        item.dataType = kCMMetadataBaseDataType_SInt8 as String
        return item
    }

    /// Счётчики. Пишет только поток кодировщика, читаются после его завершения.
    private final class Stats: @unchecked Sendable {
        let total: Int, began: Double
        private(set) var frames = 0
        private(set) var peak = 0
        private var lastReport = 0.0
        private var window: [(time: Double, frames: Int)] = []

        init(total: Int, began: Double) { self.total = max(total, 1); self.began = began }

        func frameWritten() -> ConvertProgress? {
            frames += 1
            let now = CACurrentMediaTime()
            guard now - lastReport >= 0.25 else { return nil }
            lastReport = now
            window.append((now, frames))
            window.removeAll { now - $0.time > 5 }
            let first = window[0]
            let speed = now > first.time ? Double(frames - first.frames) / (now - first.time) : 0
            let footprint = Memory.footprint
            peak = max(peak, footprint)
            return ConvertProgress(fraction: min(Double(frames) / Double(total), 1), frame: frames, totalFrames: total,
                                   speed: speed, eta: speed > 0 ? Double(max(total - frames, 0)) / speed : .infinity,
                                   footprint: footprint, available: Memory.available)
        }
    }
}

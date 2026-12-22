import AVFoundation
import SmoothCore
import VideoToolbox

struct ConvertOptions: Codable, Equatable {
    var fps = 120
    var quality = true
    /// бит/с; nil — рассчитать по размеру кадра и `bitrateQuality`.
    var bitrate: Int?
    var bitrateQuality = 1.0
    /// Короткая сторона кадра при обработке; nil — как в исходнике.
    var shortSide: Int?
    var detectCuts = true
    var cutThreshold = 0.45
    /// Через сколько созданных кадров перезапускать сессию движка; 0 — только при нехватке памяти.
    var recycleEvery = 1200
}

/// Какой кусок выходной сетки сделать.
struct ClipPlan {
    /// Метка первого кадра всего ролика; nil — взять первый прочитанный кадр.
    var origin: CMTime?
    var firstIndex: Int64 = 0
    /// Первый слот, который уже НЕ нужен; nil — до конца диапазона.
    var endIndex: Int64?
    /// Сегмент фильма: без звука и без B-кадров, чтобы склеиваться без перекодирования.
    var isSegment = false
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
    var origin = CMTime.zero
    /// Исходник дочитан до конца.
    var reachedEnd = true
    var cuts = 0
    var millisecondsPerPair = 0.0
    var fps: Int { duration > 0 ? Int((Double(frames) / duration).rounded()) : 0 }
}

/// Обрабатывает отрезок видео: декодер → движок → кодировщик, каждый в своём потоке.
final class ClipConverter: @unchecked Sendable {
    private let source: SourceVideo
    private let range: CMTimeRange
    private let options: ConvertOptions
    private let output: URL
    private let onProgress: @Sendable (ConvertProgress) -> Void
    private let plan: ClipPlan
    private let control: WorkControl
    private let size: (width: Int, height: Int)

    private let lock = NSLock()
    private var failure: Error?
    private var stopped = false
    private var sessionOrigin: CMTime?
    private var cancelQueues: (() -> Void)?
    private var closeEarly = false
    // Пишет только поток движка, читаются после его завершения.
    private var reachedEnd = false
    private var cuts = 0

    init(source: SourceVideo, start: Double, length: Double, options: ConvertOptions, output: URL,
         plan: ClipPlan = ClipPlan(), control: WorkControl = WorkControl(),
         onProgress: @escaping @Sendable (ConvertProgress) -> Void) {
        self.source = source
        let begin = max(0, min(start, source.duration - 1))
        range = CMTimeRange(start: CMTime(seconds: begin, preferredTimescale: 90_000),
                            duration: CMTime(seconds: min(length, source.duration - begin), preferredTimescale: 90_000))
        self.options = options
        self.output = output
        self.plan = plan
        self.control = control
        size = processingSize(width: source.width, height: source.height, shortSide: options.shortSide)
        self.onProgress = onProgress
    }

    func cancel() { fail(CancellationError()) }

    /// Закончить на ближайшем кадре и закрыть файл: сделанное сохранится.
    func finishEarly() { lock.withLock { closeEarly = true } }
    private var wantsEarlyFinish: Bool { lock.withLock { closeEarly } }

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

        if !plan.isSegment {
            log.add("── \(source.name): \(source.codec) \(source.width)×\(source.height)\(size.height == source.height ? "" : " → \(size.width)×\(size.height)"), \(String(format: "%.3f", source.fps)) → \(options.fps) fps, \(source.tenBit ? "10" : "8") бит\(source.hdr ? " HDR" : ""), \(options.quality ? "качество" : "быстро")")
        }
        let engine = try FrameEngine(width: size.width, height: size.height, tenBit: source.tenBit,
                                     quality: options.quality, recycleEvery: options.recycleEvery)
        let queues = PipelinePlan(bytesPerFrame: engine.bytesPerFrame, availableBytes: Memory.available)
        if !plan.isSegment {
            log.add("Отрезок \(range.start.seconds.clock) + \(Int(range.duration.seconds)) с; очереди \(queues.sourceFrames)/\(queues.outputFrames) кадров по \(engine.bytesPerFrame.megabytes); доступно памяти \(Memory.available.megabytes); нагрев: \(ProcessInfo.processInfo.thermalState.title)")
        }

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
        if !plan.isSegment { writer.metadata = metadata + [Self.fullFrameRateItem()] }
        let timescale = FrameGrid.outputTimescale(fps: options.fps)
        writer.movieTimeScale = timescale
        let videoIn = try makeVideoInput(writer: writer, format: formats.first, engineFormat: engine.pixelFormat)
        videoIn.transform = transform
        videoIn.mediaTimeScale = timescale
        writer.add(videoIn)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: nil)
        let (audioReader, audioPairs) = try await makeAudio(asset: asset, tracks: plan.isSegment ? [] : audioTracks, writer: writer)

        guard reader.startReading() else { throw AppError("Декодер не запустился: \(reader.error.map(FrameEngine.describe) ?? "неизвестная ошибка")") }
        if let audioReader, !audioReader.startReading() {
            throw AppError("Не удалось прочитать звук: \(audioReader.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
        }
        guard writer.startWriting() else { throw AppError("Кодировщик не запустился: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")") }

        let decoded = BoundedQueue<SourceFrame>(capacity: queues.sourceFrames)
        let ready = BoundedQueue<(CVPixelBuffer, Int64)>(capacity: queues.outputFrames)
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
            discardOutput()
            log.add(error is CancellationError ? "Отменено" : "ОШИБКА: \(error.localizedDescription)")
            throw error
        }
        reader.cancelReading()
        guard let origin, stats.frames > 0 else {
            writer.cancelWriting()
            discardOutput()
            guard plan.isSegment else { throw AppError("В выбранном отрезке нет кадров.") }
            return ConvertResult(url: output, sourceStart: 0, duration: 0, frames: 0, elapsed: 0, peakMemory: 0, fileSize: 0,
                                 origin: origin ?? plan.origin ?? .zero, reachedEnd: reachedEnd)
        }
        writer.endSession(atSourceTime: slotTime(plan.firstIndex + Int64(stats.frames), origin))
        await writer.finishWriting()
        guard writer.status == .completed else {
            discardOutput()
            throw AppError("Файл не записался: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
        }

        let elapsed = CACurrentMediaTime() - began
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int) ?? 0
        let perPair = engine.busySeconds / Double(max(engine.pairs, 1)) * 1000
        if !plan.isSegment {
            log.add(String(format: "Готово: %d кадров за %.1f с (%.1f к/с), файл %@", stats.frames, elapsed, Double(stats.frames) / elapsed, fileSize.megabytes))
            log.add(String(format: "Движок: %d пар, %.1f мс на пару, занят %.0f%% времени; перезапусков %d; склеек %d", engine.pairs,
                           perPair, engine.busySeconds / elapsed * 100, engine.recycles, cuts))
            log.add("Пик памяти \(stats.peak.megabytes); нагрев: \(ProcessInfo.processInfo.thermalState.title)")
        }
        return ConvertResult(url: output, sourceStart: origin.seconds, duration: Double(stats.frames) / Double(options.fps),
                             frames: stats.frames, elapsed: elapsed, peakMemory: stats.peak, fileSize: fileSize,
                             origin: origin, reachedEnd: reachedEnd, cuts: cuts, millisecondsPerPair: perPair)
    }

    private func discardOutput() { try? FileManager.default.removeItem(at: output) }

    private func slotTime(_ index: Int64, _ origin: CMTime) -> CMTime {
        origin + CMTime(value: index, timescale: CMTimeScale(options.fps))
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
        var timescale = plan.origin?.timescale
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
                let signature = options.detectCuts ? Self.signature(of: image) : nil
                return queue.push(SourceFrame(buffer: try engine.prepare(image), time: time, signature: signature))
            }
        }
        if reader.status == .failed, !isStopped {
            throw AppError("Ошибка декодера: \(reader.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
        }
        queue.finish()
    }

    private func interpolate(_ engine: FrameEngine, from queue: BoundedQueue<SourceFrame>,
                             into ready: BoundedQueue<(CVPixelBuffer, Int64)>) throws {
        guard var a = queue.pop() else {
            if !isStopped { reachedEnd = true }
            ready.finish()
            return
        }
        let origin = plan.origin ?? a.time
        self.origin = origin
        let last = plan.endIndex ?? .max
        var grid = FrameGrid(fps: options.fps)
        grid.begin(at: a.time.value, timescale: a.time.timescale, origin: origin.value, firstIndex: plan.firstIndex)
        var lastGap = CMTime(seconds: 1 / max(source.fps, 1), preferredTimescale: a.time.timescale)
        var lastWork = 0.0

        while let b = queue.pop() {
            guard control.gate(lastWork: lastWork, leave: { self.isStopped || self.wantsEarlyFinish }) else {
                // Просили закончить раньше: всё сделанное до этой пары останется в файле.
                queue.cancel()
                ready.finish()
                return
            }
            let keepGoing: Bool = try autoreleasepool {
                guard let slots = grid.advance(to: b.time.value)?.filter({ $0.index < last }) else { return true }
                defer { lastGap = b.time - a.time; a = b }
                guard !slots.isEmpty else { return true }   // запас перед началом сегмента
                let gap = b.time - a.time
                // Большая дыра в метках — это пауза в записи, а не движение: держим кадр A.
                var hold = gap.seconds > max(0.25, 4 / max(source.fps, 1))
                if !hold, let before = a.signature, let after = b.signature {
                    let difference = before.difference(to: after)
                    if difference > options.cutThreshold {
                        hold = true
                        cuts += 1
                        if !plan.isSegment, cuts <= 40 {
                            RunLog.shared.add(String(format: "Склейка на %@ (разница %.2f)", b.time.seconds.clock, difference))
                        }
                    }
                }
                var phases: [Float] = [], times: [CMTime] = []
                if !hold {
                    for slot in slots {
                        if case .blend(let phase) = slot.content {
                            phases.append(phase)
                            times.append(slotTime(slot.index, origin))
                        }
                    }
                }
                let began = CACurrentMediaTime()
                let made = phases.isEmpty ? [] : try engine.interpolate(a, b, phases: phases, times: times)
                lastWork = CACurrentMediaTime() - began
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
                return true
            }
            if !keepGoing { return }
            if grid.nextIndex >= last {
                queue.cancel()
                ready.finish()
                return
            }
        }
        if isStopped { return }
        // Последний исходный кадр держится свою обычную длительность, но не дольше выбранного отрезка.
        let end = min(a.time + lastGap, max(range.end, a.time))
        let endValue = CMTimeConvertScale(end, timescale: a.time.timescale, method: .roundHalfAwayFromZero).value
        reachedEnd = true
        for slot in grid.finish(end: endValue) {
            guard slot.index < last else { reachedEnd = false; break }
            guard ready.push((a.buffer, slot.index)) else { return }
        }
        ready.finish()
    }

    /// Отпечаток яркости прямо из декодированного кадра (8 или 10 бит, плоскость Y).
    private static func signature(of image: CVPixelBuffer) -> FrameSignature? {
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return nil }
        let row = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        if CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange {
            return FrameSignature(width: width, height: height) { x, y in
                Int(base.load(fromByteOffset: y * row + x * 2, as: UInt16.self) >> 8)
            }
        }
        return FrameSignature(width: width, height: height) { x, y in Int(base.load(fromByteOffset: y * row + x, as: UInt8.self)) }
    }

    private func encode(_ writer: AVAssetWriter, _ input: AVAssetWriterInput, _ adaptor: AVAssetWriterInputPixelBufferAdaptor,
                        from queue: BoundedQueue<(CVPixelBuffer, Int64)>, stats: Stats) throws {
        var started = false
        while let (buffer, index) = queue.pop() {
            guard let origin else { throw AppError("Нет начальной метки времени.") }
            if !started {
                writer.startSession(atSourceTime: slotTime(plan.firstIndex, origin))
                started = true
                audioMayStart.signal()
            }
            guard try waitUntilReady(input, writer) else { return }
            let time = slotTime(index, origin)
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
        let bitrate = options.bitrate ?? automaticBitrate(width: size.width, height: size.height, fps: options.fps, quality: options.bitrateQuality)
        let tenBit = source.tenBit
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: options.fps,
                AVVideoMaxKeyFrameIntervalDurationKey: plan.isSegment ? 1 : 2,   // у фильма чаще: плеер быстрее перематывает
                AVVideoAllowFrameReorderingKey: !plan.isSegment,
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
            throw AppError("Кодировщик HEVC не принял \(size.width)×\(size.height) при \(options.fps) fps.")
        }
        if !plan.isSegment { RunLog.shared.add("HEVC \(tenBit ? "Main10" : "Main"), \(bitrate / 1_000_000) Мбит/с") }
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
    static func fullFrameRateItem() -> AVMetadataItem {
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

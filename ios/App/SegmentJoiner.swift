import AVFoundation
import SmoothCore

/// Собирает сегменты в один файл без перекодирования и добавляет звук, субтитры, главы и метаданные исходника.
final class SegmentJoiner: @unchecked Sendable {
    private let source: SourceVideo
    private let job: FilmJob
    private let origin: CMTime
    private let output: URL
    private let isCancelled: @Sendable () -> Bool
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var failure: Error?

    init(source: SourceVideo, job: FilmJob, origin: CMTime, output: URL, isCancelled: @escaping @Sendable () -> Bool,
         onProgress: @escaping @Sendable (Double) -> Void) {
        self.source = source
        self.job = job
        self.origin = origin
        self.output = output
        self.isCancelled = isCancelled
        self.onProgress = onProgress
    }

    static func size(_ url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    private var stopped: Bool { isCancelled() || lock.withLock { failure != nil } }

    private struct Part { let reader: AVAssetReader; let output: AVAssetReaderTrackOutput; let offset: CMTime }

    func run() async throws {
        let fps = CMTimeScale(job.options.fps)
        let duration = CMTime(value: CMTimeValue(job.framesDone), timescale: fps)
        let asset = AVURLAsset(url: source.url)
        guard let sourceTrack = try await asset.loadTracks(withMediaType: .video).first else { throw AppError("В исходнике нет видеодорожки.") }

        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        writer.metadata = ((try? await asset.load(.metadata)) ?? []) + [ClipConverter.fullFrameRateItem()]
        writer.movieTimeScale = FrameGrid.outputTimescale(fps: job.options.fps)

        // Видео: дорожки сегментов открываем заранее, чтобы повреждённый сегмент нашёлся до записи.
        var tracks: [(AVURLAsset, AVAssetTrack, CMTime)] = []
        var format: CMFormatDescription?
        for segment in job.segments {
            let part = AVURLAsset(url: job.url(segment))
            guard let track = try await part.loadTracks(withMediaType: .video).first else { throw AppError("Сегмент \(segment.file) повреждён.") }
            if format == nil { format = try await track.load(.formatDescriptions).first }
            tracks.append((part, track, origin + CMTime(value: segment.firstIndex, timescale: fps)))
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        video.expectsMediaDataInRealTime = false
        video.transform = try await sourceTrack.load(.preferredTransform)
        video.mediaTimeScale = FrameGrid.outputTimescale(fps: job.options.fps)
        guard writer.canAdd(video) else { throw AppError("Не удалось создать видеодорожку для склейки.") }
        writer.add(video)

        // Остальные дорожки копируются как есть.
        let extras = try AVAssetReader(asset: asset)
        extras.timeRange = CMTimeRange(start: origin, duration: duration)
        var pairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        var byTrack: [CMPersistentTrackID: AVAssetWriterInput] = [:]
        var skipped: [String] = []
        for type in [AVMediaType.audio, .subtitle, .text, .closedCaption] {
            var group: [(AVAssetWriterInput, Bool)] = []
            for track in try await asset.loadTracks(withMediaType: type) {
                let (formats, language, tag, enabled) = try await track.load(.formatDescriptions, .languageCode, .extendedLanguageTag, .isEnabled)
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                out.alwaysCopiesSampleData = false
                let input = AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: formats.first)
                input.expectsMediaDataInRealTime = false
                input.languageCode = language
                input.extendedLanguageTag = tag
                input.marksOutputTrackAsEnabled = enabled
                guard formats.first != nil, extras.canAdd(out), writer.canAdd(input) else { skipped.append(type.rawValue); continue }
                extras.add(out); writer.add(input)
                pairs.append((out, input))
                byTrack[track.trackID] = input
                group.append((input, enabled))
            }
            // Несколько аудио или субтитров — варианты на выбор, а не всё сразу.
            if type != .text, group.count > 1 {
                let options = AVAssetWriterInputGroup(inputs: group.map(\.0), defaultInput: type == .audio ? (group.first { $0.1 } ?? group[0]).0 : nil)
                if writer.canAdd(options) { writer.add(options) }
            }
        }
        for chapter in (try? await sourceTrack.loadAssociatedTracks(ofType: .chapterList)) ?? [] {
            let kind = AVAssetTrack.AssociationType.chapterList.rawValue
            if let input = byTrack[chapter.trackID], video.canAddTrackAssociation(withTrackOf: input, type: kind) {
                video.addTrackAssociation(withTrackOf: input, type: kind)
            }
        }
        RunLog.shared.add("Склейка: скопировано дорожек \(pairs.count)\(skipped.isEmpty ? "" : ", не поддерживаются: \(skipped.joined(separator: ", "))")")

        if !pairs.isEmpty, !extras.startReading() {
            throw AppError("Не удалось прочитать звук: \(extras.error.map(FrameEngine.describe) ?? "неизвестная ошибка")")
        }
        guard writer.startWriting() else { throw AppError("Не удалось начать склейку: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")") }
        writer.startSession(atSourceTime: origin)

        let group = DispatchGroup()
        spawn(group) { [self] in try copyVideo(tracks, video, writer) }
        for (out, input) in pairs { spawn(group) { [self] in try copy(out, input, writer, offset: nil) ; if !stopped { input.markAsFinished() } } }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in group.notify(queue: .global()) { c.resume() } }

        if isCancelled() || lock.withLock({ failure != nil }) {
            extras.cancelReading(); writer.cancelWriting()
            throw lock.withLock { failure } ?? CancellationError()
        }
        writer.endSession(atSourceTime: origin + duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw AppError("Склейка не записалась: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")") }
    }

    private func spawn(_ group: DispatchGroup, _ work: @escaping () throws -> Void) {
        group.enter()
        let thread = Thread { [self] in
            do { try work() } catch { lock.withLock { if failure == nil { failure = error } } }
            group.leave()
        }
        thread.qualityOfService = .userInitiated
        thread.stackSize = 1 << 20
        thread.start()
    }

    private func copyVideo(_ tracks: [(AVURLAsset, AVAssetTrack, CMTime)], _ input: AVAssetWriterInput, _ writer: AVAssetWriter) throws {
        for (n, (asset, track, offset)) in tracks.enumerated() {
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            guard reader.canAdd(out) else { throw AppError("Сегмент \(n + 1) не читается.") }
            reader.add(out)
            guard reader.startReading() else { throw AppError("Сегмент \(n + 1) не читается: \(reader.error.map(FrameEngine.describe) ?? "")") }
            try copy(out, input, writer, offset: offset)
            if stopped { reader.cancelReading(); return }
            if reader.status == .failed { throw AppError("Сегмент \(n + 1): \(reader.error.map(FrameEngine.describe) ?? "ошибка чтения")") }
            onProgress(Double(n + 1) / Double(tracks.count))
        }
        input.markAsFinished()
    }

    /// Перекладывает сжатые кадры; `offset` сдвигает метки сегмента на его место в фильме.
    private func copy(_ out: AVAssetReaderTrackOutput, _ input: AVAssetWriterInput, _ writer: AVAssetWriter, offset: CMTime?) throws {
        var more = true
        while more {
            while !input.isReadyForMoreMediaData {
                if stopped { return }
                guard writer.status == .writing else { throw AppError("Склейка остановилась: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")") }
                usleep(1000)
            }
            if stopped { return }
            more = try autoreleasepool {
                guard let sample = out.copyNextSampleBuffer() else { return false }
                guard CMSampleBufferGetNumSamples(sample) > 0 else { return true }
                var ready = sample
                if let offset {
                    let timing = try sample.sampleTimingInfos().map { info in
                        CMSampleTimingInfo(duration: info.duration, presentationTimeStamp: info.presentationTimeStamp + offset,
                                           decodeTimeStamp: info.decodeTimeStamp.isValid ? info.decodeTimeStamp + offset : .invalid)
                    }
                    ready = try CMSampleBuffer(copying: sample, withNewTiming: timing)
                }
                guard input.append(ready) else { throw AppError("Склейка не приняла данные: \(writer.error.map(FrameEngine.describe) ?? "неизвестная ошибка")") }
                return true
            }
        }
    }
}

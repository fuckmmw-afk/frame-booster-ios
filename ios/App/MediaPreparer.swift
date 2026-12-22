import AVFoundation
import SmoothCore

/// Готовит файл к обработке: MP4 и MOV, которые iPhone читает сам, остаются как есть, остальное проходит через FFmpeg.
enum MediaPreparer {
    struct Prepared {
        let source: SourceVideo
        /// Файл заменён новым, исходный больше не нужен.
        let replaced: Bool
        let summary: String
        let warning: String?
    }

    /// Общается с потоком FFmpeg. `hold` возвращает true, пока работать нельзя (приложение свёрнуто).
    final class Control: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var hold: @Sendable () -> Bool = { false }
        var onProgress: @Sendable (Double) -> Void = { _ in }
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }

        fileprivate func report(_ fraction: Double) -> Int32 {
            while hold(), !isCancelled { usleep(200_000) }
            onProgress(fraction)
            return isCancelled ? 1 : 0
        }
    }

    static func prepare(_ url: URL, name: String, quality: Double = 1, control: Control) async throws -> Prepared {
        if isAppleContainer(url), let source = await open(url, name: name) {
            // iOS молча выбрасывает незнакомый звук (MP2, DTS): фильм остался бы немым.
            if await decodableAudio(url) >= Int(mp_audio_tracks(url.path)) {
                return Prepared(source: source, replaced: false, summary: "iPhone читает файл сам", warning: nil)
            }
            RunLog.shared.add("\(name): не весь звук понятен iPhone, перекладываю файл")
        }
        let output = url.deletingLastPathComponent().appendingPathComponent("prepared.mp4")
        var reason = ""
        for force in [false, true] {
            if control.isCancelled { throw CancellationError() }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            guard WorkFiles.freeSpace > size + 1_000_000_000 else { throw noSpace }
            let (code, info) = await convert(url, to: output, force: force, quality: quality, control: control)
            var error = info.error
            switch Int(code) {
            case Int(MP_OK):
                let summary = "\(text(info.container)): \(text(info.summary))"
                if let source = await open(output, name: name) {
                    return Prepared(source: source, replaced: true, summary: summary, warning: warning(info))
                }
                try? FileManager.default.removeItem(at: output)
                if info.video_transcoded != 0 { throw AppError("Файл перекодирован, но iOS его не открыла.") }
                reason = "Видео \(text(info.video)) iPhone не декодирует, перекодирую"
                RunLog.shared.add("\(name): \(reason)")
            case Int(MP_NEEDS_TRANSCODE):
                try? FileManager.default.removeItem(at: output)
            case Int(MP_CANCELLED):
                try? FileManager.default.removeItem(at: output)
                throw CancellationError()
            case Int(MP_NO_SPACE):
                try? FileManager.default.removeItem(at: output)
                throw noSpace
            default:
                try? FileManager.default.removeItem(at: output)
                throw AppError(withUnsafeBytes(of: &error) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) })
            }
        }
        throw AppError("Не удалось подготовить видео.")
    }

    private static var noSpace: AppError { AppError("Не хватает места: при подготовке рядом с оригиналом лежит второй файл. Свободно \(WorkFiles.freeSpace.megabytes).") }

    private static func warning(_ info: mp_info) -> String? {
        var notes: [String] = []
        if info.dolby_vision == 5 { notes.append("Dolby Vision профиля 5: цвета могут быть неверными, лучше взять версию HDR10 или SDR.") }
        if info.skipped_subtitles > 0 { notes.append("Субтитры-картинки (PGS, VobSub) перенести нельзя, они пропущены.") }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    private static func text<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func decodableAudio(_ url: URL) async -> Int {
        var count = 0
        for track in (try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio)) ?? [] where (try? await track.load(.isDecodable)) == true { count += 1 }
        return count
    }

    /// MP4/MOV узнаём по содержимому, а не по расширению.
    static func isAppleContainer(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url), let head = try? file.read(upToCount: 8), head.count == 8 else { return false }
        return ["ftyp", "moov", "mdat", "wide", "free", "skip"].contains(String(decoding: head[4...], as: UTF8.self))
    }

    /// Открывает файл и проверяет, что кадры из начала и середины действительно декодируются.
    private static func open(_ url: URL, name: String) async -> SourceVideo? {
        do {
            let source = try await SourceVideo.load(url: url, name: name)
            guard source.duration > 0, source.fps > 0, source.width > 0 else { return nil }
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
            for start in [0, source.duration / 2] {
                let reader = try AVAssetReader(asset: asset)
                reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(value: 5, timescale: 1))
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: source.tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
                guard reader.canAdd(out) else { return nil }
                reader.add(out)
                guard reader.startReading() else { return nil }
                var frames = 0
                while frames < 3, let sample = out.copyNextSampleBuffer() { if CMSampleBufferGetImageBuffer(sample) != nil { frames += 1 } }
                let failed = reader.status == .failed
                reader.cancelReading()
                if failed || (start == 0 && frames == 0) { return nil }
            }
            return source
        } catch {
            RunLog.shared.add("\(name): iOS не открыла файл напрямую (\(error.localizedDescription))")
            return nil
        }
    }

    private static func convert(_ input: URL, to output: URL, force: Bool, quality: Double, control: Control) async -> (Int32, mp_info) {
        await withCheckedContinuation { done in
            let thread = Thread {
                var info = mp_info()
                let context = Unmanaged.passUnretained(control).toOpaque()
                let code = mp_prepare(input.path, output.path, force ? 1 : 0, quality, { context, fraction in
                    Unmanaged<Control>.fromOpaque(context!).takeUnretainedValue().report(fraction)
                }, context, &info)
                withExtendedLifetime(control) { done.resume(returning: (code, info)) }
            }
            thread.name = "prepare"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 4 << 20
            thread.start()
        }
    }
}

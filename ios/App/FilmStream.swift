import AVFoundation

/// Готовый кусок фильма на общей шкале времени (0 — первый кадр фильма).
struct FilmChunk: Equatable {
    let url: URL
    let start: CMTime
    let duration: CMTime
    var end: CMTime { start + duration }
}

extension FilmJob {
    var chunks: [FilmChunk] {
        let fps = CMTimeScale(options.fps)
        if let resultFile {
            return [FilmChunk(url: folderURL.appendingPathComponent(resultFile), start: .zero, duration: CMTime(value: CMTimeValue(framesDone), timescale: fps))]
        }
        return segments.map {
            FilmChunk(url: url($0), start: CMTime(value: $0.firstIndex, timescale: fps), duration: CMTime(value: CMTimeValue($0.frames), timescale: fps))
        }
    }
}

/// Непрерывный поток сжатых кадров из сегментов. Список сегментов может расти прямо во время чтения.
/// `seek` и `next` вызываются с одной очереди, `chunks` — откуда угодно.
final class FilmVideoStream: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [FilmChunk] = []
    var chunks: [FilmChunk] {
        get { lock.withLock { list } }
        set { lock.withLock { list = newValue } }
    }

    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var current: FilmChunk?
    /// Начиная с этого времени кадры показываются; более ранние нужны только декодеру.
    private var showFrom = CMTime.zero
    private var position = CMTime.zero
    private var foundKeyframe = false

    func seek(to time: CMTime) {
        reader?.cancelReading()
        reader = nil
        position = time
    }

    /// nil — готовые кадры пока закончились.
    func next() -> CMSampleBuffer? {
        while true {
            if reader == nil, !open() { return nil }
            guard let output, let current else { return nil }
            guard let sample = output.copyNextSampleBuffer() else {
                let failed = reader?.status == .failed
                reader = nil
                if failed { return nil }   // файл мог исчезнуть после склейки; новый список вот-вот придёт
                position = current.end
                continue
            }
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            if !foundKeyframe {
                guard Self.isKeyframe(sample) else { continue }
                foundKeyframe = true
            }
            guard let timing = try? sample.sampleTimingInfos().map({ info in
                CMSampleTimingInfo(duration: info.duration, presentationTimeStamp: info.presentationTimeStamp + current.start,
                                   decodeTimeStamp: info.decodeTimeStamp.isValid ? info.decodeTimeStamp + current.start : .invalid)
            }), let moved = try? CMSampleBuffer(copying: sample, withNewTiming: timing) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(moved)
            if time < showFrom { Self.hide(moved) } else { position = time }
            return moved
        }
    }

    private func open() -> Bool {
        // Половина кадра запаса: метки сегментов сходятся ровно, но сравнивать время впритык не стоит.
        let slack = CMTime(value: 1, timescale: 1000)
        guard let chunk = chunks.first(where: { $0.start <= position + slack && position + slack < $0.end }) else { return false }
        let asset = AVURLAsset(url: chunk.url)
        guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { return false }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        // Ключевые кадры стоят раз в секунду: отступаем назад и находим ближайший.
        let inside = max(position - chunk.start - CMTime(value: 12, timescale: 10), .zero)
        reader.timeRange = CMTimeRange(start: inside, duration: .positiveInfinity)
        guard reader.startReading() else { return false }
        self.reader = reader
        self.output = output
        current = chunk
        showFrom = position
        foundKeyframe = false
        return true
    }

    static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]], let first = all.first
        else { return true }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }

    static func isHidden(_ sample: CMSampleBuffer) -> Bool {
        let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        return all?.first?[kCMSampleAttachmentKey_DoNotDisplay] as? Bool ?? false
    }

    private static func hide(_ sample: CMSampleBuffer) {
        guard let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) else { return }
        for i in 0..<CFArrayGetCount(all) {
            let item = unsafeBitCast(CFArrayGetValueAtIndex(all, i), to: CFMutableDictionary.self)
            CFDictionarySetValue(item, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
    }
}

/// Звук прямо из исходника, сдвинутый на шкалу фильма.
final class FilmAudioStream: @unchecked Sendable {
    private let asset: AVURLAsset
    private let origin: CMTime
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    var trackID: CMPersistentTrackID?

    init(url: URL, origin: CMTime) {
        asset = AVURLAsset(url: url)
        self.origin = origin
    }

    func seek(to time: CMTime) {
        reader?.cancelReading()
        reader = nil
        let tracks = asset.tracks(withMediaType: .audio)
        guard let track = tracks.first(where: { $0.trackID == trackID }) ?? tracks.first(where: \.isEnabled) ?? tracks.first,
              let reader = try? AVAssetReader(asset: asset) else { return }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: origin + time, duration: .positiveInfinity)
        guard reader.startReading() else { return }
        self.reader = reader
        self.output = output
    }

    func next() -> CMSampleBuffer? {
        guard reader != nil, let output else { return nil }
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            guard let timing = try? sample.sampleTimingInfos().map({ info in
                CMSampleTimingInfo(duration: info.duration, presentationTimeStamp: info.presentationTimeStamp - origin, decodeTimeStamp: .invalid)
            }), let moved = try? CMSampleBuffer(copying: sample, withNewTiming: timing) else { continue }
            return moved
        }
        return nil
    }
}

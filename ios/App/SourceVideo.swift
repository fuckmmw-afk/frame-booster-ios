import AVFoundation
import SmoothCore
import VideoToolbox

/// Всё, что нужно знать об исходнике до запуска.
struct SourceVideo {
    let url: URL
    let name: String
    let duration: Double
    /// Основная частота, определённая по меткам кадров.
    let fps: Double
    /// Средняя за весь ролик, из заголовка: по ней считается число кадров.
    let averageFPS: Double
    let isVariableRate: Bool
    /// Размер закодированного кадра (без поворота).
    let width: Int
    let height: Int
    /// Размер на экране, с учётом поворота.
    let displaySize: CGSize
    /// Поворот при показе, в радианах.
    let rotation: CGFloat
    let tenBit: Bool
    let hdr: Bool
    let codec: String
    let audioTracks: Int

    static func load(url: URL, name: String) async throws -> SourceVideo {
        // VP9 в iOS есть, но приложение должно включить его само.
        if #available(iOS 26.2, *) { VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9) }
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        do { tracks = try await asset.loadTracks(withMediaType: .video) } catch {
            throw AppError("iOS не может открыть этот файл. Подходят MP4, MOV и M4V; MKV и WebM нужно сначала перепаковать в MP4.\n(\(error.localizedDescription))")
        }
        guard let track = tracks.first else { throw AppError("В файле нет видеодорожки.") }
        let (natural, transform, fps, formats) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions)
        guard let format = formats.first else { throw AppError("Не удалось прочитать формат видео.") }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        let ext = CMFormatDescriptionGetExtensions(format) as? [String: Any] ?? [:]
        let transfer = ext[kCVImageBufferTransferFunctionKey as String] as? String
        let hdr = transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
            || transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
        let bits = ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? Int ?? 8
        let sub = CMFormatDescriptionGetMediaSubType(format)
        let codec = String([24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((sub >> $0) & 0xff))) })
        let duration = try await asset.load(.duration).seconds
        let detected = DetectedFrameRate(windows: await Self.sampleTimes(track, duration: duration))
        let shown = CGRect(origin: .zero, size: natural).applying(transform)
        return SourceVideo(
            url: url, name: name,
            duration: duration,
            fps: detected?.fps ?? Double(fps), averageFPS: Double(fps), isVariableRate: detected?.isVariable ?? false,
            width: Int(size.width), height: Int(size.height),
            displaySize: CGSize(width: abs(shown.width), height: abs(shown.height)),
            rotation: atan2(transform.b, transform.a),
            tenBit: hdr || bits > 8, hdr: hdr, codec: codec,
            audioTracks: try await asset.loadTracks(withMediaType: .audio).count)
    }

    /// Метки кадров из начала, середины и ближе к концу. Курсор читает только таблицу кадров, поэтому это быстро.
    private static func sampleTimes(_ track: AVAssetTrack, duration: Double) async -> [[Double]] {
        guard (try? await track.load(.canProvideSampleCursors)) == true else { return [] }
        let starts = duration > 60 ? [0, duration * 0.4, duration * 0.8] : [0]
        return starts.compactMap { start in
            guard let cursor = track.makeSampleCursor(presentationTimeStamp: CMTime(seconds: start, preferredTimescale: 90_000)) else { return nil }
            var times = [cursor.presentationTimeStamp.seconds]
            while times.count < 300, cursor.stepInPresentationOrder(byCount: 1) == 1 { times.append(cursor.presentationTimeStamp.seconds) }
            return times
        }
    }

    /// «23,976 fps» или «30 fps, плавает (в среднем 27,4)».
    var rateText: String {
        func text(_ v: Double) -> String { v.formatted(.number.precision(.fractionLength(0...3))) }
        guard isVariableRate else { return "\(text(fps)) fps" }
        return "\(text(fps)) fps, плавает (в среднем \(averageFPS.formatted(.number.precision(.fractionLength(0...1)))))"
    }

    /// Причина, по которой движок Apple не возьмёт это видео, или nil.
    func problem(targetFPS: Int, shortSide: Int?) -> String? {
        let size = processingSize(width: width, height: height, shortSide: shortSide)
        if let p = EngineSupport.problem(width: size.width, height: size.height) { return p }
        if fps >= Double(targetFPS) - 0.5 {
            return "В видео уже \(fps.formatted(.number.precision(.fractionLength(0...2)))) fps. Выберите частоту выше."
        }
        return nil
    }
}

enum EngineSupport {
    static var isSupported: Bool { VTFrameRateConversionConfiguration.isSupported }
    static var minimum: CMVideoDimensions? { VTFrameRateConversionConfiguration.minimumDimensions }
    static var maximum: CMVideoDimensions? { VTFrameRateConversionConfiguration.maximumDimensions }

    static func problem(width: Int, height: Int) -> String? {
        guard isSupported else { return "Это устройство не поддерживает качественную интерполяцию Apple (VTFrameRateConversion)." }
        if let m = maximum, m.width > 0, m.height > 0, width > Int(m.width) || height > Int(m.height) {
            return "Кадр \(width)×\(height) больше предела движка \(m.width)×\(m.height)."
        }
        if let m = minimum, width < Int(m.width) || height < Int(m.height) {
            return "Кадр \(width)×\(height) меньше минимума движка \(m.width)×\(m.height)."
        }
        // iOS 27 пределов не сообщает, поэтому последнее слово за самой конфигурацией.
        if VTFrameRateConversionConfiguration(frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
                                              qualityPrioritization: .quality,
                                              revision: VTFrameRateConversionConfiguration.defaultRevision) == nil {
            return "Движок Apple не принимает кадр \(width)×\(height). Выберите меньший размер обработки."
        }
        return nil
    }

    static var report: String {
        func text(_ d: CMVideoDimensions?) -> String { d.map { "\($0.width)×\($0.height)" } ?? "не указан" }
        var machine = [CChar](repeating: 0, count: 64), size = 64
        sysctlbyname("hw.machine", &machine, &size, nil, 0)
        return """
        Устройство: \(String(cString: machine)), iOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        Память: всего \(Int(ProcessInfo.processInfo.physicalMemory).megabytes), доступно приложению \(Memory.available.megabytes)
        Движок Apple: \(isSupported ? "поддерживается" : "НЕ поддерживается")
        Размер кадра: от \(text(minimum)) до \(text(maximum))
        """
    }
}

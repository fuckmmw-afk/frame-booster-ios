import AVFoundation
import SmoothCore
import VideoToolbox

struct SourceFrame {
    let buffer: CVPixelBuffer
    let time: CMTime
    var signature: FrameSignature?
}

/// Обёртка над VTFrameProcessor: сессия, пулы кадров, перезапуск сессии и учёт памяти.
/// Используется только из одного потока. Основано на FrameBooster (MIT, © 2026 Webber Huang).
final class FrameEngine {
    let pixelFormat: OSType
    private let configuration: VTFrameRateConversionConfiguration
    private var processor: VTFrameProcessor?
    private let sourcePool: CVPixelBufferPool
    private let outputPool: CVPixelBufferPool
    private let transfer: VTPixelTransferSession
    private let recycleEvery: Int
    private var sinceRecycle = 0
    private var lastNext: CMTime?

    /// Память одного кадра в формате движка.
    var bytesPerFrame: Int { frameBytes }
    private let frameBytes: Int

    private(set) var pairs = 0
    private(set) var busySeconds = 0.0
    private(set) var recycles = 0

    /// Ниже этого запаса сессия перезапускается раньше срока.
    private let lowMemory = 900_000_000
    /// Если и после перезапуска осталось меньше, честно останавливаемся, пока iOS не убила приложение.
    private let criticalMemory = 350_000_000

    init(width: Int, height: Int, tenBit: Bool, quality: Bool, recycleEvery: Int) throws {
        if let problem = EngineSupport.problem(width: width, height: height) { throw AppError(problem) }
        guard let config = VTFrameRateConversionConfiguration(
            frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
            qualityPrioritization: quality ? .quality : .normal,
            revision: VTFrameRateConversionConfiguration.defaultRevision)
        else { throw AppError("Движок Apple не принял размер кадра \(width)×\(height).") }
        configuration = config
        self.recycleEvery = recycleEvery

        let formats = config.supportedPixelFormats
        let ten = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let eight = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let preferred = tenBit ? [ten, eight] : [eight, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, ten]
        guard let format = preferred.first(where: formats.contains) ?? formats.first
        else { throw AppError("Движок Apple не сообщил ни одного формата кадра.") }
        pixelFormat = format

        sourcePool = try Self.pool(config.sourcePixelBufferAttributes, width, height, format)
        outputPool = try Self.pool(config.destinationPixelBufferAttributes, width, height, format)
        frameBytes = CVPixelBufferGetDataSize(try Self.buffer(outputPool))
        var session: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr, let session
        else { throw AppError("Не удалось создать конвертер кадров.") }
        transfer = session
        RunLog.shared.add("Формат кадра \(Self.name(format)); движок умеет: \(formats.map(Self.name).joined(separator: ", "))")
        try start()
    }

    deinit {
        processor?.endSession()
        VTPixelTransferSessionInvalidate(transfer)
    }

    static func name(_ f: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((f >> $0) & 0xff) }
        return bytes.allSatisfy { (32...126).contains($0) } ? String(bytes: bytes, encoding: .ascii)! : "\(f)"
    }

    private func start() throws {
        let p = VTFrameProcessor()
        do { try p.startSession(configuration: configuration) } catch {
            throw AppError("Движок Apple не запустился: \(Self.describe(error))")
        }
        processor = p
        sinceRecycle = 0
        lastNext = nil
    }

    private func recycleIfNeeded() throws {
        // 0 означает, что система не сообщила лимит.
        let reported = Memory.available
        let before = reported > 0 ? reported : .max
        guard (recycleEvery > 0 && sinceRecycle >= recycleEvery) || (before < lowMemory && sinceRecycle > 200) else {
            if before < criticalMemory { throw AppError("Почти закончилась память: осталось \(before.megabytes). Обработка остановлена.") }
            return
        }
        let began = CACurrentMediaTime(), used = Memory.footprint
        try autoreleasepool {
            processor?.endSession()
            processor = nil
            CVPixelBufferPoolFlush(outputPool, .excessBuffers)
            CVPixelBufferPoolFlush(sourcePool, .excessBuffers)
            try start()
        }
        recycles += 1
        RunLog.shared.add(String(format: "Перезапуск сессии №%d за %.2f с: занято %@ → %@, доступно %@", recycles,
                                 CACurrentMediaTime() - began, used.megabytes, Memory.footprint.megabytes, Memory.available.megabytes))
        if reported > 0, Memory.available < criticalMemory {
            throw AppError("Память не освободилась после перезапуска движка: осталось \(Memory.available.megabytes).")
        }
    }

    /// Копирует декодированный кадр в буфер того вида, который требует движок. Вызывается из потока декодера.
    func prepare(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
        let copy = try Self.buffer(sourcePool)
        let status = VTPixelTransferSessionTransferImage(transfer, from: image, to: copy)
        guard status == noErr else { throw AppError("Не удалось скопировать кадр (\(status)).") }
        CVBufferPropagateAttachments(image, copy)
        return copy
    }

    /// Кадры между A и B в заданных фазах.
    func interpolate(_ a: SourceFrame, _ b: SourceFrame, phases: [Float], times: [CMTime]) throws -> [CVPixelBuffer] {
        try recycleIfNeeded()
        guard let processor else { throw AppError("Движок не запущен.") }
        let buffers = try phases.map { _ in try Self.buffer(outputPool) }
        let targets = zip(buffers, times).compactMap { VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: $1) }
        guard targets.count == phases.count,
              let source = VTFrameProcessorFrame(buffer: a.buffer, presentationTimeStamp: a.time),
              let next = VTFrameProcessorFrame(buffer: b.buffer, presentationTimeStamp: b.time),
              let parameters = VTFrameRateConversionParameters(
                sourceFrame: source, nextFrame: next, opticalFlow: nil, interpolationPhase: phases,
                submissionMode: lastNext == a.time ? .sequential : .random, destinationFrames: targets)
        else { throw AppError("Движок не принял параметры кадра.") }

        let began = CACurrentMediaTime()
        let done = DispatchSemaphore(value: 0)
        let failure = ErrorBox()
        processor.process(parameters: parameters) { _, error in
            failure.error = error
            done.signal()
        }
        done.wait()
        if let error = failure.error { throw AppError("Ошибка интерполяции: \(Self.describe(error))") }
        busySeconds += CACurrentMediaTime() - began
        pairs += 1
        sinceRecycle += phases.count
        lastNext = b.time
        for buffer in buffers { CVBufferPropagateAttachments(a.buffer, buffer) }
        return buffers
    }

    private final class ErrorBox: @unchecked Sendable { var error: Error? }

    static func describe(_ error: Error) -> String {
        let e = error as NSError
        return "\(e.localizedDescription) [\(e.domain) \(e.code)]"
    }

    private static func pool(_ base: [String: Any], _ width: Int, _ height: Int, _ format: OSType) throws -> CVPixelBufferPool {
        var attributes = base
        attributes[kCVPixelBufferWidthKey as String] = width
        attributes[kCVPixelBufferHeightKey as String] = height
        attributes[kCVPixelBufferPixelFormatTypeKey as String] = format
        if attributes[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            attributes[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        }
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else { throw AppError("Не удалось создать пул кадров (\(status)).") }
        return pool
    }

    private static func buffer(_ pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw AppError("Не хватило памяти на кадр (\(status)).") }
        return buffer
    }
}

/// Размеры очередей конвейера, рассчитанные от реально доступной приложению памяти.
public struct PipelinePlan: Equatable {
    public let sourceFrames: Int
    public let outputFrames: Int

    /// Узкое место — движок (99% времени), поэтому длинные очереди скорости не дают.
    /// Кадр 4K в формате движка (RGBA half) занимает 66 МБ; под очереди идёт не больше 1 ГБ.
    public init(bytesPerFrame: Int, availableBytes: Int) {
        let budget = min(max(availableBytes, 0) / 5, 1_000_000_000)
        let frames = budget / max(bytesPerFrame, 1)
        sourceFrames = min(max(frames / 4, 2), 8)
        outputFrames = min(max(frames * 3 / 4, 6), 40)
    }
}

/// Битрейт HEVC для заданного размера и fps, бит/с. `quality` 1 — высокое качество.
public func automaticBitrate(width: Int, height: Int, fps: Int, quality: Double = 1) -> Int {
    // Соседние кадры при высоком fps почти одинаковы, поэтому после 60 fps рост вдвое слабее.
    let effective = fps <= 60 ? Double(fps) : 60 + Double(fps - 60) * 0.5
    let bits = Double(width * height) * effective * 0.2 * quality
    return Int(min(max(bits, 4_000_000), 200_000_000))
}

/// Размер обработки: короткая сторона не больше `shortSide`, пропорции сохранены, стороны чётные.
public func processingSize(width: Int, height: Int, shortSide: Int?) -> (width: Int, height: Int) {
    guard let shortSide, min(width, height) > shortSide else { return (width, height) }
    let scale = Double(shortSide) / Double(min(width, height))
    func even(_ v: Int) -> Int { max(2, Int((Double(v) * scale / 2).rounded()) * 2) }
    return (even(width), even(height))
}

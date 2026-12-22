/// Размеры очередей конвейера, рассчитанные от реально доступной приложению памяти.
public struct PipelinePlan: Equatable {
    public let sourceFrames: Int
    public let outputFrames: Int
    public let bytesPerFrame: Int

    /// Под кадры отдаём четверть доступного, но не больше 1,5 ГБ: на 17 Pro с 12 ГБ
    /// этого хватает на длинные очереди, а запас остаётся движку и кодировщику.
    public init(width: Int, height: Int, tenBit: Bool, availableBytes: Int) {
        bytesPerFrame = max(1, width * height * 3 / 2 * (tenBit ? 2 : 1))
        let budget = min(max(availableBytes, 0) / 4, 1_500_000_000)
        let frames = budget / bytesPerFrame
        sourceFrames = min(max(frames / 5, 2), 12)
        outputFrames = min(max(frames * 4 / 5, 6), 60)
    }
}

/// Битрейт HEVC «высокое качество» для заданного размера и fps, бит/с.
public func automaticBitrate(width: Int, height: Int, fps: Int) -> Int {
    // Соседние кадры при высоком fps почти одинаковы, поэтому после 60 fps рост вдвое слабее.
    let effective = fps <= 60 ? Double(fps) : 60 + Double(fps - 60) * 0.5
    let bits = Double(width * height) * effective * 0.2
    return Int(min(max(bits, 8_000_000), 200_000_000))
}

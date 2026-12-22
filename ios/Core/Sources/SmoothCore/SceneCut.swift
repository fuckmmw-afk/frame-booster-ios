/// Отпечаток кадра для поиска склеек: гистограммы яркости по сетке 4×4.
/// По блокам, а не по всему кадру, поэтому видно и смену композиции при той же общей яркости.
public struct FrameSignature {
    static let grid = 4, bins = 32
    /// Гистограммы блоков подряд, сумма каждой равна 1.
    public let histograms: [Float]

    /// `luma(x, y)` возвращает яркость 0…255. Берётся около 25 тысяч точек при любом размере кадра.
    public init(width: Int, height: Int, luma: (_ x: Int, _ y: Int) -> Int) {
        var sums = [Float](repeating: 0, count: Self.grid * Self.grid * Self.bins)
        var counts = [Float](repeating: 0, count: Self.grid * Self.grid)
        let stepX = max(1, width / 210), stepY = max(1, height / 120)
        for y in stride(from: stepY / 2, to: height, by: stepY) {
            let row = y * Self.grid / height
            for x in stride(from: stepX / 2, to: width, by: stepX) {
                let block = row * Self.grid + x * Self.grid / width
                // Точка делится между двумя соседними корзинами, чтобы плавное затемнение не выглядело скачком.
                let position = Float(min(max(luma(x, y), 0), 255)) / 255 * Float(Self.bins - 1)
                let bin = min(Int(position), Self.bins - 2), part = position - Float(bin)
                sums[block * Self.bins + bin] += 1 - part
                sums[block * Self.bins + bin + 1] += part
                counts[block] += 1
            }
        }
        for block in 0..<counts.count where counts[block] > 0 {
            for bin in 0..<Self.bins { sums[block * Self.bins + bin] /= counts[block] }
        }
        histograms = sums
    }

    /// 0 — кадры одинаковы, 1 — ничего общего.
    public func difference(to other: FrameSignature) -> Double {
        var total: Float = 0
        for i in histograms.indices { total += abs(histograms[i] - other.histograms[i]) }
        return Double(total) / 2 / Double(Self.grid * Self.grid)
    }
}

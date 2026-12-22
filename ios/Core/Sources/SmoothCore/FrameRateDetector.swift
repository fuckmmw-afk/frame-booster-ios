/// Частота кадров, измеренная по реальным меткам времени, а не по заголовку файла.
public struct DetectedFrameRate: Equatable {
    /// Основная частота ролика; близкая к стандартной приводится к ней (23,976, 25, 29,97…).
    public let fps: Double
    /// Шаг между кадрами заметно гуляет: запись экрана, некоторые камеры и мессенджеры.
    public let isVariable: Bool

    static let standard: [Double] = [12, 15, 24000 / 1001, 24, 25, 30000 / 1001, 30, 48000 / 1001, 48, 50, 60000 / 1001, 60, 90, 100, 120000 / 1001, 120, 240]

    /// `windows` — метки кадров в секундах из нескольких мест ролика, в порядке показа.
    public init?(windows: [[Double]]) {
        let steps = windows.flatMap { times in zip(times.dropFirst(), times).map { $0 - $1 } }.filter { $0 > 1e-6 }
        guard steps.count >= 2 else { return nil }
        let median = steps.sorted()[steps.count / 2]
        // Метки часто округлены до миллисекунды, поэтому усредняем все шаги, близкие к типичному.
        let regular = steps.filter { abs($0 - median) <= median * 0.25 }
        let measured = Double(regular.count) / regular.reduce(0, +)
        isVariable = Double(regular.count) < Double(steps.count) * 0.95
        let nearest = Self.standard.min { abs($0 - measured) < abs($1 - measured) }!
        fps = abs(nearest - measured) / nearest < 0.004 ? nearest : measured
    }
}

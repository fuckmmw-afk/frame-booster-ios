/// Выходная сетка кадров: слот k стоит ровно в k/fps секунд от первого исходного кадра.
///
/// Вся арифметика целочисленная, поэтому на двухчасовом фильме дрейфа нет.
/// Время исходных кадров берётся из их реальных меток, а не из «25 fps» в заголовке.
public struct FrameGrid {
    public struct Slot: Equatable {
        public enum Content: Equatable {
            /// Исходный кадр A без изменений.
            case first
            /// Исходный кадр B без изменений (слот почти совпал с ним).
            case second
            /// Кадр между A и B.
            case blend(Float)
        }
        public let index: Int64
        public let content: Content
    }

    public let fps: Int64
    /// Доля интервала, в пределах которой слот считается совпавшим с исходным кадром.
    public let tolerance: Double
    public private(set) var nextIndex: Int64 = 0
    private var timescale: Int64 = 1
    private var origin: Int64 = 0
    private var previous: Int64 = 0

    public init(fps: Int, tolerance: Double = 0.01) {
        precondition(fps > 0)
        self.fps = Int64(fps)
        self.tolerance = tolerance
    }

    /// Timescale выходного файла: кратен 600 и целевому fps, так что шаг сетки — целое число.
    public static func outputTimescale(fps: Int) -> Int32 {
        var a = 600, b = fps
        while b != 0 { (a, b) = (b, a % b) }
        return Int32(600 / a * fps)
    }

    /// Первый исходный кадр. Все следующие метки должны быть в том же timescale.
    public mutating func begin(at value: Int64, timescale: Int32) {
        begin(at: value, timescale: timescale, origin: value, firstIndex: 0)
    }

    /// Продолжение с середины: сетка по-прежнему отсчитывается от `origin`, но выдаёт слоты с `firstIndex`.
    /// Кадр `value` должен стоять не позже слота `firstIndex`.
    public mutating func begin(at value: Int64, timescale: Int32, origin: Int64, firstIndex: Int64) {
        self.timescale = Int64(timescale)
        self.origin = origin
        previous = value - origin
        nextIndex = firstIndex
    }

    /// Слоты в промежутке [A, B), где A — предыдущий кадр, B — кадр с меткой `value`.
    /// Кадры с повторной или отступившей назад меткой возвращают nil: их надо пропустить.
    public mutating func advance(to value: Int64) -> [Slot]? {
        let next = value - origin
        guard next > previous else { return nil }
        var slots: [Slot] = []
        let span = (next - previous) * fps
        while nextIndex * timescale < next * fps {
            let phase = Double(nextIndex * timescale - previous * fps) / Double(span)
            let content: Slot.Content
            if phase <= tolerance { content = .first }
            else if phase >= 1 - tolerance { content = .second }
            else { content = .blend(Float(phase)) }
            slots.append(Slot(index: nextIndex, content: content))
            nextIndex += 1
        }
        previous = next
        return slots
    }

    /// Слоты от последнего кадра до конца ролика: они повторяют последний кадр.
    public mutating func finish(end value: Int64) -> [Slot] {
        let end = max(value - origin, previous)
        var slots: [Slot] = []
        while nextIndex * timescale < end * fps {
            slots.append(Slot(index: nextIndex, content: .first))
            nextIndex += 1
        }
        return slots
    }
}

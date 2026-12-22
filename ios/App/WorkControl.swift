import Foundation

/// Общий «шлагбаум» перед каждой парой кадров: ручная пауза и защита от перегрева.
final class WorkControl: @unchecked Sendable {
    enum State: Equatable { case running, cooling, overheated, paused }

    private let lock = NSLock()
    private var userPaused = false
    private var current = State.running
    private var hot = false
    var thermalState: () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }

    var state: State { lock.withLock { current } }
    var isPaused: Bool {
        get { lock.withLock { userPaused } }
        set { lock.withLock { userPaused = newValue } }
    }

    private func set(_ state: State) {
        let old = lock.withLock { () -> State in let old = current; current = state; return old }
        guard old != state else { return }
        switch state {
        case .overheated: RunLog.shared.add("Перегрев: пауза, пока iPhone не остынет")
        case .cooling: RunLog.shared.add("iPhone горячий: работаю с паузами")
        case .running where old == .overheated || old == .cooling: RunLog.shared.add("iPhone остыл: полная скорость")
        default: break
        }
    }

    /// Держит поток, пока работать нельзя. false — вызывающий просил уйти.
    func gate(lastWork: Double, leave: () -> Bool) -> Bool {
        while true {
            if leave() { return false }
            if isPaused { set(.paused); usleep(200_000); continue }
            let thermal = thermalState()
            // После критического нагрева ждём, пока остынет с запасом, иначе работа будет дёргаться.
            if thermal == .critical || (hot && thermal == .serious) {
                hot = true
                set(.overheated)
                usleep(500_000)
                continue
            }
            hot = false
            if thermal == .serious {
                set(.cooling)
                usleep(UInt32(min(max(lastWork, 0.02), 1) * 1_000_000))   // половина времени — отдых
            } else {
                set(.running)
            }
            return !leave()
        }
    }
}

import BackgroundTasks
import UIKit

/// Фон. Кадры в фоне делать нельзя: движку нужен GPU, а iPhone его свёрнутым приложениям не даёт
/// (проверено на iPhone 17 Pro, iOS 27.3: ошибка -12905). Поэтому при сворачивании сегмент аккуратно закрывается,
/// а BGContinuedProcessingTask используется только для склейки, где GPU не нужен.
final class BackgroundWork: FilmEnvironment, @unchecked Sendable {
    private let lock = NSLock()
    private var inBackground = false
    private var touchedBackground = false
    private var hardwareBlocked = false
    private var task: BGContinuedProcessingTask?
    private var identifier: String?
    private var converter: ClipConverter?
    private var assertion = UIBackgroundTaskIdentifier.invalid
    private var observers: [NSObjectProtocol] = []
    private var title = ""
    private var finished = false
    private var joining = false

    @MainActor
    func start(title: String) {
        self.title = title
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in self?.entered() },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in self?.returned() },
        ]
    }

    /// Просит у iOS длительную работу. Вызывать только с экрана.
    private func submit() {
        guard let base = (Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])?.first else { return }
        let identifier = base.replacingOccurrences(of: "*", with: UUID().uuidString)
        guard BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil, launchHandler: { [weak self] task in
            guard let self, let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
            granted(task)
        }) else {
            RunLog.shared.add("Фон: iOS не приняла идентификатор \(identifier). Возможно, при подписи изменился bundle ID")
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: "Склеиваю файл")
        request.strategy = .queue
        do {
            try BGTaskScheduler.shared.submit(request)
            lock.withLock { self.identifier = identifier }
        } catch {
            RunLog.shared.add("Фон: iOS отказала: \(FrameEngine.describe(error))")
        }
    }

    private func granted(_ task: BGContinuedProcessingTask) {
        let late = lock.withLock { if !finished { self.task = task }; return finished }
        if late { task.setTaskCompleted(success: true); return }
        task.progress.totalUnitCount = 1000
        task.expirationHandler = { [weak self] in self?.expired() }
        RunLog.shared.add("Фон: iOS разрешила работать свёрнутым")
    }

    private func expired() {
        let (task, background) = lock.withLock { () -> (BGContinuedProcessingTask?, Bool) in
            defer { self.task = nil; identifier = nil }
            return (self.task, inBackground)
        }
        RunLog.shared.add("Фон: iOS остановила фоновую работу")
        if background { closeSegment() }
        task?.setTaskCompleted(success: false)
    }

    private func entered() {
        let canWork = lock.withLock { () -> Bool in
            inBackground = true
            touchedBackground = true
            return joining && task != nil && !hardwareBlocked
        }
        RunLog.shared.add(canWork ? "Приложение свёрнуто, склеиваю в фоне" : "Приложение свёрнуто, сохраняю сделанное и жду возвращения")
        if !canWork { closeSegment() }
    }

    private func returned() {
        let needsTask = lock.withLock { () -> Bool in
            inBackground = false
            return joining && task == nil && !hardwareBlocked && !finished
        }
        RunLog.shared.add("Приложение снова на экране")
        if needsTask { submit() }
    }

    /// Просит сохранить сделанное и берёт у iOS несколько секунд, чтобы успеть закрыть файл.
    private func closeSegment() {
        DispatchQueue.main.async { [self] in
            let converter = lock.withLock { self.converter }
            guard let converter else { return }
            if assertion == .invalid {
                assertion = UIApplication.shared.beginBackgroundTask { [weak self] in self?.releaseAssertion() }
            }
            converter.finishEarly()
        }
    }

    private func releaseAssertion() {
        DispatchQueue.main.async { [self] in
            guard assertion != .invalid else { return }
            UIApplication.shared.endBackgroundTask(assertion)
            assertion = .invalid
        }
    }

    func report(_ status: FilmStatus) {
        guard let task = lock.withLock({ self.task }) else { return }
        task.progress.completedUnitCount = Int64(status.joinFraction * 1000)
    }

    @MainActor
    func finish(success: Bool) {
        let (task, identifier) = lock.withLock { () -> (BGContinuedProcessingTask?, String?) in
            finished = true
            defer { self.task = nil; self.identifier = nil }
            return (self.task, self.identifier)
        }
        if let task { task.setTaskCompleted(success: success) }
        else if let identifier { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        releaseAssertion()
    }

    // MARK: - FilmEnvironment

    func waitUntilAllowed(joining: Bool) async throws {
        while lock.withLock({ inBackground && (!joining || task == nil || hardwareBlocked) }) {
            try await Task.sleep(for: .milliseconds(500))
        }
        if joining { lock.withLock { touchedBackground = inBackground } }
    }

    func joiningStarted() async {
        let onScreen = lock.withLock { () -> Bool in joining = true; return !inBackground }
        if onScreen { submit() }
    }

    func segmentStarted(_ converter: ClipConverter) {
        let mustClose = lock.withLock { () -> Bool in
            self.converter = converter
            touchedBackground = inBackground
            return inBackground
        }
        if mustClose { closeSegment() }
    }

    func segmentEnded() {
        lock.withLock { converter = nil }
        releaseAssertion()
    }

    func isInterruption(_ error: Error) -> Bool {
        let (touched, blocked) = lock.withLock { () -> (Bool, BGContinuedProcessingTask?) in
            guard touchedBackground, inBackground, let task else { return (touchedBackground, nil) }
            // Время в фоне дали, но движок или кодировщик всё равно отказали.
            hardwareBlocked = true
            self.task = nil
            return (true, task)
        }
        if let blocked {
            RunLog.shared.add("Фон: склейка в фоне не удалась: \(error.localizedDescription). Повторю на экране")
            blocked.setTaskCompleted(success: false)
        }
        return touched
    }
}

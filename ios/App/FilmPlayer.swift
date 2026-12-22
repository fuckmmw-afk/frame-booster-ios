import AVFoundation
import Observation
import UIKit

/// Плеер, который показывает фильм, пока тот ещё обрабатывается.
/// Сам дожидается новых сегментов и продолжает без перезапуска.
@MainActor @Observable
final class FilmPlayer: Identifiable {
    struct AudioTrack: Identifiable, Equatable { let id: CMPersistentTrackID; let title: String }

    let title: String
    let rotation: CGFloat
    @ObservationIgnored let layer = AVSampleBufferDisplayLayer()

    private(set) var position = 0.0
    private(set) var readyEnd = 0.0
    private(set) var duration = 0.0
    private(set) var isPlaying = false
    /// Хотим играть, но готовые кадры закончились.
    private(set) var isWaiting = false
    private(set) var complete = false
    private(set) var audioTracks: [AudioTrack] = []
    private(set) var audioTrack: CMPersistentTrackID?

    @ObservationIgnored private let synchronizer = AVSampleBufferRenderSynchronizer()
    @ObservationIgnored private let audioRenderer = AVSampleBufferAudioRenderer()
    @ObservationIgnored private let video = FilmVideoStream()
    @ObservationIgnored private let audio: FilmAudioStream
    @ObservationIgnored private let videoFeed: Feed
    @ObservationIgnored private let audioFeed: Feed
    @ObservationIgnored private var timer: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var display: DisplayMeter?
    @ObservationIgnored private var seekID = 0
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var waits = 0

    init(source: SourceVideo, job: FilmJob) {
        title = source.name
        rotation = source.rotation
        audio = FilmAudioStream(url: source.url, origin: job.origin ?? .zero)
        let video = video, audio = audio, renderer = layer.sampleBufferRenderer
        videoFeed = Feed(name: "video", renderer: renderer, seek: { video.seek(to: $0) }, next: { video.next() })
        audioFeed = Feed(name: "audio", renderer: audioRenderer, seek: { audio.seek(to: $0) }, next: { audio.next() })
        layer.videoGravity = .resizeAspect
        layer.preferredDynamicRange = .high
        synchronizer.addRenderer(renderer)
        synchronizer.addRenderer(audioRenderer)
        update(job)
        Task { await loadAudioTracks(source.url) }
    }

    // MARK: - Состояние фильма

    func update(_ job: FilmJob) {
        let fps = Double(job.options.fps)
        video.chunks = job.chunks
        complete = job.reachedEnd
        readyEnd = Double(job.framesDone) / fps
        duration = complete ? readyEnd : max(Double(job.totalFrames) / fps, readyEnd)
        videoFeed.moreAvailable()
        resumeIfReady()
    }

    private func loadAudioTracks(_ url: URL) async {
        guard let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio), tracks.count > 1 else { return }
        var found: [AudioTrack] = []
        for (n, track) in tracks.enumerated() {
            let tag = try? await track.load(.extendedLanguageTag)
            let code = try? await track.load(.languageCode)
            let language = (tag ?? code).flatMap { $0 == "und" ? nil : Locale.current.localizedString(forLanguageCode: $0) }
            found.append(AudioTrack(id: track.trackID, title: "\(n + 1). \(language?.capitalized ?? "Дорожка")"))
        }
        audioTracks = found
        if audioTrack == nil { audioTrack = tracks.first(where: \.isEnabled)?.trackID ?? tracks[0].trackID }
    }

    func select(audio id: CMPersistentTrackID) {
        audioTrack = id
        let stream = audio
        audioFeed.queue.async { stream.trackID = id }
        seek(to: position)
    }

    // MARK: - Управление

    func appear() {
        try? AVAudioSession.sharedInstance().setActive(true)
        timer = synchronizer.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        display = DisplayMeter { _ in }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pause() }
            },
            // После фона декодер сброшен, показываем кадр заново.
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { guard let self else { return }; self.seek(to: self.position) }
            },
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
                if began { MainActor.assumeIsolated { self?.pause() } }
            },
        ]
        isPlaying = true
        seek(to: position)
    }

    func disappear() {
        synchronizer.rate = 0
        isPlaying = false
        if let timer { synchronizer.removeTimeObserver(timer) }
        timer = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        display?.stop()
        display = nil
        videoFeed.stop()
        audioFeed.stop()
        let renderer = layer.sampleBufferRenderer, waits = waits, place = position.clock
        Task {
            guard let m = await renderer.videoPerformanceMetrics() else { return }
            RunLog.shared.add("Плеер: показано до \(place), кадров \(m.totalNumberOfFrames), пропущено \(m.numberOfDroppedFrames), ожиданий \(waits)")
        }
    }

    func toggle() {
        if isPlaying { pause() } else {
            isPlaying = true
            if complete && position >= duration - 0.1 { seek(to: 0) } else { resumeIfReady(force: true) }
        }
    }

    func pause() {
        isPlaying = false
        isWaiting = false
        synchronizer.rate = 0
    }

    func seek(to time: Double) {
        let target = min(max(time, 0), max(readyEnd - 0.05, 0))
        position = target
        seekID += 1
        let id = seekID
        seeking = true
        synchronizer.rate = 0
        let at = CMTime(seconds: target, preferredTimescale: 90_000)
        Task {
            async let v: Void = videoFeed.restart(at: at)
            async let a: Void = audioFeed.restart(at: at)
            _ = await (v, a)
            guard id == seekID else { return }
            seeking = false
            synchronizer.setRate(0, time: at)
            isWaiting = false
            resumeIfReady(force: true)
        }
    }

    private func resumeIfReady(force: Bool = false) {
        guard isPlaying, !seeking, timer != nil, synchronizer.rate == 0 || isWaiting else { return }
        let ahead = readyEnd - position
        // Сам возобновляет с запасом, чтобы не дёргаться на каждом сегменте; по нажатию — сразу.
        guard complete || ahead > (force ? 0.3 : 15) else { isWaiting = true; return }
        isWaiting = false
        // Декодеру нужно время пройти от ключевого кадра до нужного.
        let host = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 3, timescale: 10)
        synchronizer.setRate(1, time: CMTime(seconds: position, preferredTimescale: 90_000), atHostTime: host)
    }

    private func tick(_ time: Double) {
        guard !seeking, isPlaying, !isWaiting else { return }
        position = min(max(time, 0), duration)
        if layer.sampleBufferRenderer.status == .failed || layer.sampleBufferRenderer.requiresFlushToResumeDecoding {
            RunLog.shared.add("Плеер: декодер сбросился, \(layer.sampleBufferRenderer.error.map(FrameEngine.describe) ?? "перезапускаю")")
            seek(to: position)
            return
        }
        if complete {
            if position >= duration - 0.05 { pause() }
        } else if position >= readyEnd - 0.2 {
            synchronizer.rate = 0
            isWaiting = true
            waits += 1
        }
    }

    /// Подаёт сэмплы в рендерер со своей очереди.
    private final class Feed: @unchecked Sendable {
        let queue: DispatchQueue
        private let renderer: any AVQueuedSampleBufferRendering
        private let seek: (CMTime) -> Void
        private let next: () -> CMSampleBuffer?
        private var running = false
        private var starved = false

        init(name: String, renderer: any AVQueuedSampleBufferRendering, seek: @escaping (CMTime) -> Void, next: @escaping () -> CMSampleBuffer?) {
            queue = DispatchQueue(label: "smooth.player.\(name)", qos: .userInteractive)
            self.renderer = renderer
            self.seek = seek
            self.next = next
        }

        func restart(at time: CMTime) async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                queue.async { [self] in
                    if running { renderer.stopRequestingMediaData() }
                    renderer.flush()
                    seek(time)
                    running = true
                    request()
                    c.resume()
                }
            }
        }

        func moreAvailable() {
            queue.async { [self] in if running && starved { request() } }
        }

        func stop() {
            queue.async { [self] in
                if running { renderer.stopRequestingMediaData() }
                running = false
                renderer.flush()
            }
        }

        private func request() {
            starved = false
            renderer.requestMediaDataWhenReady(on: queue) { [weak self] in
                guard let self, running, !starved else { return }
                while renderer.isReadyForMoreMediaData {
                    let more = autoreleasepool { () -> Bool in
                        guard let sample = self.next() else { return false }
                        self.renderer.enqueue(sample)
                        return true
                    }
                    if !more {
                        renderer.stopRequestingMediaData()
                        starved = true
                        return
                    }
                }
            }
        }
    }
}

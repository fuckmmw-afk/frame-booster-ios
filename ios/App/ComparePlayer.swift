import AVFoundation
import Observation
import SwiftUI

/// Два плеера, запущенные от одних часов: исходник и результат идут кадр в кадр.
@MainActor @Observable
final class ComparePlayer {
    let before: AVPlayer
    let after: AVPlayer
    let duration: Double
    private let offset: Double
    private(set) var isPlaying = false
    private(set) var position = 0.0
    private(set) var screenHz = 0
    var rate: Float = 1 { didSet { if isPlaying { play(from: position) } } }

    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var starting: Task<Void, Never>?
    @ObservationIgnored private var display: DisplayMeter?

    init(source: URL, result: ConvertResult) {
        func player(_ url: URL) -> AVPlayer {
            let item = AVPlayerItem(url: url)
            item.audioTimePitchAlgorithm = .timeDomain
            let player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .pause
            return player
        }
        before = player(source)
        before.isMuted = true
        after = player(result.url)
        offset = result.sourceStart
        duration = result.duration
    }

    func appear() {
        observer = after.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        display = DisplayMeter { [weak self] hz in self?.screenHz = hz }
        play(from: 0)
    }

    func disappear() {
        starting?.cancel()
        before.pause(); after.pause()
        if let observer { after.removeTimeObserver(observer) }
        observer = nil
        display?.stop()
        display = nil
    }

    private func tick(_ time: Double) {
        guard isPlaying, starting == nil else { return }
        position = min(max(time, 0), duration)
        if time >= duration - 0.06 { play(from: 0) }
    }

    func toggle() {
        if isPlaying { pause() } else { play(from: position >= duration - 0.1 ? 0 : position) }
    }

    func pause() {
        starting?.cancel(); starting = nil
        before.pause(); after.pause()
        isPlaying = false
    }

    func scrub(to time: Double) {
        pause()
        position = time
        before.seek(to: at(offset + time), toleranceBefore: .zero, toleranceAfter: .zero)
        after.seek(to: at(time), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func at(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 90_000) }

    private func play(from time: Double) {
        starting?.cancel()
        isPlaying = true
        position = time
        before.pause(); after.pause()
        starting = Task {
            // Оба ролика должны быть готовы, иначе общий старт невозможен.
            for _ in 0..<200 {
                if before.status == .readyToPlay, after.status == .readyToPlay,
                   before.currentItem?.status == .readyToPlay, after.currentItem?.status == .readyToPlay { break }
                try? await Task.sleep(for: .milliseconds(25))
                if Task.isCancelled { return }
            }
            async let a = before.seek(to: at(offset + time), toleranceBefore: .zero, toleranceAfter: .zero)
            async let b = after.seek(to: at(time), toleranceBefore: .zero, toleranceAfter: .zero)
            _ = await (a, b)
            if Task.isCancelled { return }
            let host = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 15, timescale: 100)
            before.setRate(rate, time: at(offset + time), atHostTime: host)
            after.setRate(rate, time: at(time), atHostTime: host)
            starting = nil
        }
    }
}

/// Просит экран держать 120 Гц и меряет, сколько он даёт на самом деле.
@MainActor
private final class DisplayMeter: NSObject {
    private var link: CADisplayLink?
    private var frames = 0
    private var since = 0.0
    private let report: (Int) -> Void

    init(report: @escaping (Int) -> Void) {
        self.report = report
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    func stop() { link?.invalidate(); link = nil }

    @objc private func step(_ link: CADisplayLink) {
        if since == 0 { since = link.timestamp; return }
        frames += 1
        if link.timestamp - since >= 1 {
            report(Int((Double(frames) / (link.timestamp - since)).rounded()))
            frames = 0
            since = link.timestamp
        }
    }
}

struct CompareVideo: UIViewRepresentable {
    let before: AVPlayer
    let after: AVPlayer
    /// Доля ширины слева, где виден исходник.
    let split: CGFloat

    func makeUIView(context: Context) -> CompareUIView { CompareUIView(before: before, after: after) }
    func updateUIView(_ view: CompareUIView, context: Context) { view.split = split }
}

final class CompareUIView: UIView {
    private let beforeLayer = AVPlayerLayer(), afterLayer = AVPlayerLayer(), clip = CALayer()
    var split: CGFloat = 0.5 { didSet { if split != oldValue { place() } } }

    init(before: AVPlayer, after: AVPlayer) {
        super.init(frame: .zero)
        beforeLayer.player = before
        afterLayer.player = after
        clip.masksToBounds = true
        clip.addSublayer(beforeLayer)
        layer.addSublayer(afterLayer)
        layer.addSublayer(clip)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() { super.layoutSubviews(); place() }

    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        beforeLayer.frame = bounds
        afterLayer.frame = bounds
        clip.frame = CGRect(x: 0, y: 0, width: bounds.width * split, height: bounds.height)
        CATransaction.commit()
    }
}

struct SingleVideo: UIViewRepresentable {
    let player: AVPlayer
    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
    }
    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        (view.layer as? AVPlayerLayer)?.player = player
        return view
    }
    func updateUIView(_ view: LayerView, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}

import AVFoundation
import SwiftUI

struct PlayerScreen: View {
    @Environment(AppModel.self) private var model
    let player: FilmPlayer
    @State private var controls = true
    @State private var hide: Task<Void, Never>?
    @State private var dragging: Double?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            FilmLayerView(layer: player.layer, rotation: player.rotation).ignoresSafeArea()
            Color.clear.contentShape(.rect).ignoresSafeArea()
                .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { controls.toggle() }; scheduleHide() }
                .accessibilityLabel("Видео").accessibilityAddTraits(.isButton)
            if player.isWaiting {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large)
                    Text("Жду следующие кадры").font(.headline)
                    Text(advice).font(.subheadline).multilineTextAlignment(.center).monospacedDigit()
                }
                .padding(24).background(.black.opacity(0.6), in: .rect(cornerRadius: 20)).padding(32)
                .allowsHitTesting(false)
            }
            if controls { overlay.transition(.opacity) }
        }
        .statusBarHidden(!controls)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .onAppear { player.appear(); scheduleHide() }
        .onDisappear { hide?.cancel(); player.disappear() }
    }

    private var overlay: some View {
        VStack {
            HStack(spacing: 12) {
                Button("Закрыть", systemImage: "xmark") { model.player = nil }
                    .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.large)
                Text(player.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if player.audioTracks.count > 1 {
                    Menu {
                        ForEach(player.audioTracks) { track in
                            Button { player.select(audio: track.id) } label: {
                                if track.id == player.audioTrack { Label(track.title, systemImage: "checkmark") } else { Text(track.title) }
                            }
                        }
                    } label: { Label("Звук", systemImage: "waveform").labelStyle(.iconOnly) }
                        .buttonStyle(.glass).controlSize(.large)
                }
            }
            Spacer()
            if !player.isWaiting {
                HStack(spacing: 40) {
                    skip(-10, "gobackward.10")
                    Button(player.isPlaying ? "Пауза" : "Играть", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                        player.toggle(); scheduleHide()
                    }
                    .labelStyle(.iconOnly).font(.system(size: 44)).frame(width: 80, height: 80)
                    skip(10, "goforward.10")
                }
                .shadow(radius: 8)
                Spacer()
            }
            VStack(spacing: 8) {
                Scrubber(position: dragging ?? player.position, ready: player.readyEnd, duration: player.duration,
                         onDrag: { dragging = $0; hide?.cancel() },
                         onEnd: { player.seek(to: $0); dragging = nil; scheduleHide() })
                HStack {
                    Text((dragging ?? player.position).clock)
                    Spacer()
                    Text(player.duration.clock)
                }
                .font(.subheadline)
                if !player.complete, !player.isWaiting { Text(advice).font(.footnote).foregroundStyle(.secondary) }
            }
            .monospacedDigit()
        }
        .padding(20)
        .background {
            LinearGradient(colors: [.black.opacity(0.6), .clear, .clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea().allowsHitTesting(false)
        }
    }

    private func skip(_ seconds: Double, _ icon: String) -> some View {
        Button(seconds > 0 ? "Вперёд на 10 секунд" : "Назад на 10 секунд", systemImage: icon) {
            player.seek(to: player.position + seconds); scheduleHide()
        }
        .labelStyle(.iconOnly).font(.title).frame(width: 60, height: 60)
    }

    /// Сколько готово и когда можно смотреть до конца без остановок.
    private var advice: String {
        guard model.isPlayerFilmRunning else { return "Готово до \(player.readyEnd.clock). Обработка остановлена" }
        switch model.filmState {
        case .overheated: return "Готово до \(player.readyEnd.clock). iPhone остывает, обработка на паузе"
        case .paused: return "Готово до \(player.readyEnd.clock). Обработка на паузе"
        default: break
        }
        let status = model.filmStatus
        guard status.speed > 0, status.eta.isFinite else { return "Готово до \(player.readyEnd.clock)" }
        let pace = status.speed / Double(model.filmFPS)
        let wait = status.eta - (player.duration - player.position)
        let speed = String(format: "обработка %.1f×", pace)
        return wait <= 0 ? "Готово до \(player.readyEnd.clock), \(speed). Хватит до конца без остановок"
                         : "Готово до \(player.readyEnd.clock), \(speed). Без остановок можно через \(wait.clock)"
    }

    private func scheduleHide() {
        hide?.cancel()
        hide = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, player.isPlaying else { return }
            withAnimation(.easeOut(duration: 0.3)) { controls = false }
        }
    }
}

private struct Scrubber: View {
    let position: Double
    let ready: Double
    let duration: Double
    let onDrag: (Double) -> Void
    let onEnd: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width, total = max(duration, 0.1)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.2)).frame(height: 6)
                Capsule().fill(.white.opacity(0.45)).frame(width: width * min(ready / total, 1), height: 6)
                Capsule().fill(.white).frame(width: width * min(position / total, 1), height: 6)
                Circle().fill(.white).frame(width: 18, height: 18).offset(x: width * min(position / total, 1) - 9)
            }
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { onDrag(time($0.location.x, width)) }
                .onEnded { onEnd(time($0.location.x, width)) })
        }
        .frame(height: 44)
        .accessibilityElement()
        .accessibilityLabel("Позиция")
        .accessibilityValue("\(position.clock) из \(duration.clock)")
        .accessibilityAdjustableAction { onEnd(min(max(position + ($0 == .increment ? 10 : -10), 0), ready)) }
    }

    /// Дальше готовой части перемотать нельзя.
    private func time(_ x: CGFloat, _ width: CGFloat) -> Double {
        min(max(Double(x / max(width, 1)) * duration, 0), ready)
    }
}

struct FilmLayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    let rotation: CGFloat
    func makeUIView(context: Context) -> Host { Host(layer, rotation) }
    func updateUIView(_ view: Host, context: Context) {}

    final class Host: UIView {
        private let video: AVSampleBufferDisplayLayer
        private let rotation: CGFloat
        init(_ video: AVSampleBufferDisplayLayer, _ rotation: CGFloat) {
            self.video = video
            self.rotation = rotation
            super.init(frame: .zero)
            layer.addSublayer(video)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Видео с камеры хранится лёжа, поворот указан отдельно.
            let sideways = abs(sin(rotation)) > 0.5
            video.setAffineTransform(.identity)
            video.bounds = CGRect(origin: .zero, size: sideways ? CGSize(width: bounds.height, height: bounds.width) : bounds.size)
            video.position = CGPoint(x: bounds.midX, y: bounds.midY)
            video.setAffineTransform(CGAffineTransform(rotationAngle: rotation))
            CATransaction.commit()
        }
    }
}

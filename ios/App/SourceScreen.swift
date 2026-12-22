import AVFoundation
import SwiftUI

struct SourceScreen: View {
    @Environment(AppModel.self) private var model
    let source: SourceVideo
    let pick: (RootView.Sheet) -> Void
    @State private var player: AVPlayer
    @State private var custom = false
    @State private var confirmFilm = false

    init(source: SourceVideo, pick: @escaping (RootView.Sheet) -> Void) {
        self.source = source
        self.pick = pick
        _player = State(initialValue: AVPlayer(url: source.url))
    }

    private var lastStart: Double { max(0, source.duration - min(model.testLength, source.duration)) }

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                SingleVideo(player: player)
                    .aspectRatio(source.displaySize, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 420)
                    .clipShape(.rect(cornerRadius: 16))

                VStack(alignment: .leading, spacing: 4) {
                    Text(source.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(info).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Начало теста")
                        Spacer()
                        Text(model.startTime.clock).monospacedDigit().font(.headline)
                    }
                    if lastStart > 0 {
                        Slider(value: $model.startTime, in: 0...lastStart).accessibilityLabel("Начало теста")
                        HStack(spacing: 8) {
                            ForEach([-60, -10, -1, 1, 10, 60], id: \.self) { step in
                                Button(step > 0 ? "+\(step)" : "−\(-step)") {
                                    model.startTime = min(max(model.startTime + Double(step), 0), lastStart)
                                }
                                .font(.subheadline.monospacedDigit())
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .accessibilityLabel("\(step) секунд")
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Частота кадров")
                        Spacer()
                        Text("\(source.fps.formatted(.number.precision(.fractionLength(0...3)))) → \(model.fps)").foregroundStyle(.secondary).monospacedDigit()
                    }
                    Picker("Частота кадров", selection: Binding(
                        get: { custom ? 0 : model.fps },
                        set: { custom = $0 == 0; if $0 > 0 { model.fps = $0 } }
                    )) {
                        ForEach([60, 90, 120], id: \.self) { Text("\($0)").tag($0) }
                        Text("Своя").tag(0)
                    }
                    .pickerStyle(.segmented)
                    if custom {
                        Stepper("\(model.fps) fps", value: $model.fps, in: 30...240).monospacedDigit()
                        if model.fps > 120 {
                            Text("Экран iPhone показывает не больше 120 кадров в секунду.").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Размер обработки")
                    Picker("Размер обработки", selection: $model.shortSide) {
                        Text("Исходный").tag(0)
                        ForEach([1440, 1080, 720].filter { $0 < min(source.width, source.height) || $0 == model.shortSide }, id: \.self) { Text("\($0)p").tag($0) }
                    }
                    .pickerStyle(.segmented)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Всё видео").font(.headline)
                    Text(forecast).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    if tight {
                        Label("Места может не хватить: свободно \(WorkFiles.freeSpace.megabytes). Уменьшите размер или битрейт.", systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(.orange)
                    }
                }

                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.orange)
                }

                PickButtons(pick: pick)
            }
            .padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 12) {
                Button { model.runTest() } label: {
                    Text("Тест \(Int(min(model.testLength, source.duration).rounded())) с").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                Button { confirmFilm = true } label: {
                    Text("Всё видео").font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
            .controlSize(.extraLarge)
            .disabled(model.problem != nil)
            .padding(.horizontal, 20).padding(.bottom, 8)
        }
        .confirmationDialog("Обработать всё видео?", isPresented: $confirmFilm, titleVisibility: .visible) {
            Button("Начать") { model.startFilm() }
        } message: {
            Text(forecast + "\n\nПоставьте iPhone на зарядку и снимите чехол. Работу можно прервать и продолжить в любой момент.")
        }
        .onAppear {
            custom = ![60, 90, 120].contains(model.fps)
            model.startTime = min(model.startTime, lastStart)
            seek()
        }
        .onChange(of: model.startTime) { seek() }
    }

    private func seek() {
        let slack = CMTime(value: 1, timescale: 10)
        player.seek(to: CMTime(seconds: model.startTime, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack)
    }

    private var tight: Bool { model.estimate.map { $0.bytes * 2 + 3_000_000_000 > WorkFiles.freeSpace } ?? false }

    private var forecast: String {
        guard let e = model.estimate else { return "" }
        let time: String
        if let seconds = e.seconds {
            let value = Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
            time = e.exact ? "Около \(value) без учёта пауз на нагрев" : "Грубо \(value), точнее скажет тест"
        } else { time = "Время станет известно после теста" }
        return "\(time). Файл около \(e.bytes.megabytes), на склейку временно нужно ещё столько же."
    }

    private var info: String {
        "\(source.width)×\(source.height) · \(source.rateText) · \(source.duration.clock)\(source.hdr ? " · HDR" : "")"
    }
}

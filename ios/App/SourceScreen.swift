import AVFoundation
import SwiftUI

struct SourceScreen: View {
    @Environment(AppModel.self) private var model
    let source: SourceVideo
    let pick: (RootView.Sheet) -> Void
    @State private var player: AVPlayer
    @State private var custom = false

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
                    Text("Частота кадров")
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

                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.orange)
                }

                PickButtons(pick: pick)
            }
            .padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            Button { model.runTest() } label: {
                Text("Тест \(Int(min(model.testLength, source.duration).rounded())) секунд")
                    .font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.extraLarge)
            .disabled(model.problem != nil)
            .padding(.horizontal, 20).padding(.bottom, 8)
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

    private var info: String {
        let fps = source.fps.formatted(.number.precision(.fractionLength(0...3)))
        return "\(source.width)×\(source.height) · \(fps) fps · \(source.duration.clock)\(source.hdr ? " · HDR" : "")"
    }
}

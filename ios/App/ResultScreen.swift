import SwiftUI

struct ResultScreen: View {
    @Environment(AppModel.self) private var model
    let source: SourceVideo
    let result: ConvertResult
    @State private var player: ComparePlayer
    @State private var split: CGFloat = 0.5
    @State private var exporting = false
    @State private var confirmLeave = false

    init(source: SourceVideo, result: ConvertResult) {
        self.source = source
        self.result = result
        _player = State(initialValue: ComparePlayer(source: source.url, result: result))
    }

    var body: some View {
        @Bindable var player = player
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                comparison
                HStack(spacing: 16) {
                    Button(player.isPlaying ? "Пауза" : "Играть", systemImage: player.isPlaying ? "pause.fill" : "play.fill") { player.toggle() }
                        .labelStyle(.iconOnly).font(.title2).frame(width: 44, height: 44)
                    Slider(value: Binding(get: { player.position }, set: { player.scrub(to: $0) }), in: 0...max(player.duration, 0.1))
                        .accessibilityLabel("Позиция")
                    Text(player.position.clock).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                }
                Picker("Скорость просмотра", selection: $player.rate) {
                    Text("1×").tag(Float(1)); Text("½×").tag(Float(0.5)); Text("¼×").tag(Float(0.25))
                }
                .pickerStyle(.segmented)

                if player.screenHz > 0, player.screenHz < 100 {
                    Label("Экран сейчас работает на \(player.screenHz) Гц, поэтому 120 fps не видно. Обычно мешает режим энергосбережения или нагрев.",
                          systemImage: "exclamationmark.triangle")
                        .font(.subheadline).foregroundStyle(.orange)
                }

                Text("\(result.frames) кадров за \(result.elapsed.clock), \(String(format: "%.1f", Double(result.frames) / result.elapsed)) к/с · \(result.fileSize.megabytes) · пик памяти \(result.peakMemory.megabytes)")
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()

                VStack(spacing: 12) {
                    if model.isFilmResult {
                        Button { player.pause(); model.watch() } label: { Label("Смотреть на весь экран", systemImage: "play.fill").frame(maxWidth: .infinity) }
                            .buttonStyle(.glass)
                    }
                    Button { model.saveToPhotos(result.url) } label: {
                        Label(model.savedToPhotos ? "Сохранено в Фото" : "Сохранить в Фото",
                              systemImage: model.savedToPhotos ? "checkmark" : "square.and.arrow.down")
                            .foregroundStyle(.black).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(model.savedToPhotos || model.saving)
                    Button { exporting = true } label: { Label("Сохранить в Файлы", systemImage: "folder").frame(maxWidth: .infinity) }
                        .buttonStyle(.glass)
                    Button { if model.isFilmResult { confirmLeave = true } else { leave() } } label: { Text(model.isFilmResult ? "Закончить с этим фильмом" : "Другой отрезок").frame(maxWidth: .infinity) }
                        .buttonStyle(.glass)
                }
                .controlSize(.large)
            }
            .padding(20)
        }
        .onAppear { player.appear() }
        .onDisappear { player.disappear() }
        .confirmationDialog("Удалить готовый фильм из приложения?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { leave() }
        } message: { Text("Копии, сохранённые в Фото или Файлы, останутся.") }
        .sheet(isPresented: $exporting) { FileExporter(url: result.url).ignoresSafeArea() }
    }

    private func leave() { player.disappear(); model.backToSource() }

    private var comparison: some View {
        CompareVideo(before: player.before, after: player.after, split: split)
            .overlay {
                GeometryReader { geo in
                    Rectangle().fill(.white).frame(width: 2)
                        .position(x: geo.size.width * split, y: geo.size.height / 2)
                    Color.clear.contentShape(.rect)
                        .gesture(DragGesture(minimumDistance: 4).onChanged { split = min(max($0.location.x / geo.size.width, 0), 1) })
                }
            }
            .overlay(alignment: .topLeading) { tag("\(Int(source.fps.rounded()))").opacity(split > 0.15 ? 1 : 0) }
            .overlay(alignment: .topTrailing) { tag("\(model.fps)").opacity(split < 0.85 ? 1 : 0) }
            .aspectRatio(source.displaySize, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: 520)
            .clipShape(.rect(cornerRadius: 16))
            .accessibilityElement()
            .accessibilityLabel("Сравнение: слева исходник, справа результат")
            .accessibilityAdjustableAction { split = min(max(split + ($0 == .increment ? 0.1 : -0.1), 0), 1) }
    }

    private func tag(_ text: String) -> some View {
        Text(text + " fps").font(.caption.weight(.semibold)).monospacedDigit()
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.black.opacity(0.6), in: .capsule).padding(10)
    }
}

import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.path) {
            LibraryScreen()
                .navigationDestination(for: String.self) { FilmDetail(id: $0) }
        }
        .fullScreenCover(item: $model.player) { PlayerScreen(player: $0) }
        .alert("Не получилось", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(model.alert ?? "") }
        .onOpenURL { model.path = []; model.addFiles([$0]) }
        .task { model.start() }
    }
}

/// Экран одного фильма: что показать, зависит от его состояния.
struct FilmDetail: View {
    @Environment(AppModel.self) private var model
    let id: String

    var body: some View {
        Group {
            if let item = model.item(id) {
                switch model.state(of: item) {
                case .waiting: PrepareScreen(item: item, fraction: nil)
                case .preparing(let fraction): PrepareScreen(item: item, fraction: fraction)
                case .failed(let reason): FailedScreen(item: item, reason: reason)
                case .ready, .queued: if let source = item.source { SourceScreen(item: item, source: source) }
                case .testing: ProcessingScreen()
                case .running: FilmScreen(item: item)
                case .unfinished(let job): UnfinishedScreen(item: item, job: job)
                case .tested(let result): if let source = item.source { ResultScreen(id: id, source: source, result: result, isFilm: false).id(result.url) }
                case .done(let result): if let source = item.source { ResultScreen(id: id, source: source, result: result, isFilm: true).id(result.url) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(model.item(id)?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PrepareScreen: View {
    let item: FilmItem
    let fraction: Double?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            if let fraction {
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .font(.system(size: 72, weight: .semibold, design: .rounded)).monospacedDigit()
                ProgressView(value: fraction)
                Text("Готовлю файл").font(.title2.weight(.semibold))
            } else { Text("Ждёт подготовки").font(.title2.weight(.semibold)) }
            Text("MKV с H.264 или HEVC просто перекладывается в MP4 без потери качества. Старые форматы вроде Xvid и WMV перекодируются, это дольше. Держите приложение на экране.")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
    }
}

struct FailedScreen: View {
    @Environment(AppModel.self) private var model
    let item: FilmItem
    let reason: String
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle").font(.system(size: 48)).foregroundStyle(.orange)
            Text("Файл не открылся").font(.title2.weight(.semibold))
            Text(reason).foregroundStyle(.secondary).textSelection(.enabled)
            Spacer()
            Button { model.retryPrepare(item.id) } label: { Text("Попробовать ещё раз").frame(maxWidth: .infinity) }.buttonStyle(.glass)
            Button(role: .destructive) { model.delete(item.id) } label: { Text("Удалить").frame(maxWidth: .infinity) }.buttonStyle(.glass)
        }
        .controlSize(.extraLarge)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
    }
}

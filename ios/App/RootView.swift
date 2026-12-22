import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var sheet: Sheet?
    @State private var importProgress: Progress?

    enum Sheet: String, Identifiable { case photos, files, settings; var id: String { rawValue } }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Group {
                switch model.phase {
                case .empty: EmptyScreen(pick: { sheet = $0 })
                case .importing: ImportScreen(progress: importProgress)
                case .ready:
                    if let source = model.source { SourceScreen(source: source, pick: { sheet = $0 }).id(source.url) }
                case .processing: ProcessingScreen()
                case .film: FilmScreen()
                case .unfinished(let job): UnfinishedScreen(job: job)
                case .done(let result):
                    if let source = model.source { ResultScreen(source: source, result: result) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Smooth")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Настройки", systemImage: "gearshape") { sheet = .settings }
                }
            }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .photos:
                PhotoVideoPicker(onProgress: { importProgress = $0; model.phase = .importing(nil) }, onPick: model.imported)
                    .ignoresSafeArea()
            case .files:
                FileVideoPicker(onPick: { importProgress = nil; model.imported($0) }).ignoresSafeArea()
            case .settings: SettingsScreen()
            }
        }
        .fullScreenCover(item: $model.player) { PlayerScreen(player: $0) }
        .alert("Не получилось", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(model.alert ?? "") }
    }
}

struct PickButtons: View {
    let pick: (RootView.Sheet) -> Void
    var body: some View {
        HStack(spacing: 12) {
            Button { pick(.photos) } label: { Label("Фото", systemImage: "photo").frame(maxWidth: .infinity) }
            Button { pick(.files) } label: { Label("Файлы", systemImage: "folder").frame(maxWidth: .infinity) }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
    }
}

struct EmptyScreen: View {
    let pick: (RootView.Sheet) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Text("25 → 120").font(.system(size: 64, weight: .semibold, design: .rounded)).monospacedDigit()
            Text("Выберите видео, и приложение дорисует недостающие кадры прямо на iPhone.")
                .font(.title3).foregroundStyle(.secondary)
            if !EngineSupport.isSupported {
                Label("Это устройство не поддерживает движок Apple", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Spacer()
            PickButtons(pick: pick)
            Text("MP4, MOV, M4V. Файлы MKV iOS не читает.").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        }
        .padding(24)
    }
}

struct ImportScreen: View {
    let progress: Progress?
    var body: some View {
        VStack(spacing: 16) {
            if let progress { ProgressView(progress).labelsHidden() } else { ProgressView() }
            Text("Получаю видео. Если оно в iCloud, сначала скачается оригинал.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
        }
        .padding(32)
    }
}

import SwiftUI

struct LibraryScreen: View {
    @Environment(AppModel.self) private var model
    @State private var sheet: Sheet?
    @State private var deleting: FilmItem?

    enum Sheet: String, Identifiable { case photos, files, settings, link; var id: String { rawValue } }

    var body: some View {
        Group {
            if model.items.isEmpty, model.imports.isEmpty { empty } else { list }
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("Фильмы")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Настройки", systemImage: "gearshape") { sheet = .settings }
            }
            if !model.items.isEmpty || !model.imports.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Добавить", systemImage: "plus") {
                        Button("Из Файлов", systemImage: "folder") { sheet = .files }
                        Button("Из Фото", systemImage: "photo") { sheet = .photos }
                        Button("По ссылке", systemImage: "link") { sheet = .link }
                    }
                }
            }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .photos: PhotoVideoPicker(onPick: model.addPhotos).ignoresSafeArea()
            case .files: FileVideoPicker(onPick: model.addFiles).ignoresSafeArea()
            case .settings: SettingsScreen()
            case .link: LinkImportScreen()
            }
        }
        .confirmationDialog("Удалить «\(deleting?.title ?? "")»?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { item in
            Button("Удалить", role: .destructive) { model.delete(item.id) }
        } message: { _ in Text("Исходник, прогресс и результат удалятся из приложения. Копии в Фото и Файлах останутся.") }
    }

    private var list: some View {
        List {
            ForEach(model.imports) { row in
                HStack(spacing: 14) {
                    Poster(item: nil)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(row.name).font(.headline).lineLimit(2)
                        if let progress = row.progress { ProgressView(progress).labelsHidden() } else { Text("Ждёт загрузки").font(.subheadline).foregroundStyle(.secondary) }
                    }
                }
                .listRowBackground(Color.clear)
            }
            ForEach(model.items) { item in
                NavigationLink(value: item.id) { FilmRow(item: item) }
                    .listRowBackground(Color.clear)
                    .swipeActions { if canDelete(item) { Button("Удалить", systemImage: "trash") { deleting = item }.tint(.red) } }
                    .contextMenu {
                        switch model.state(of: item) {
                        case .ready, .unfinished: Button("Обработать", systemImage: "play") { model.enqueue([item.id]) }
                        case .queued: Button("Убрать из очереди", systemImage: "minus.circle") { model.dequeue(item.id) }
                        default: EmptyView()
                        }
                        if canDelete(item) { Button("Удалить", systemImage: "trash", role: .destructive) { deleting = item } }
                    }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) { mainButton.padding(.horizontal, 20).padding(.bottom, 8) }
    }

    @ViewBuilder private var mainButton: some View {
        let candidates = model.candidates
        if !model.queue.isEmpty, !model.isBusy {
            prominent("Продолжить очередь (\(model.queue.count))") { model.runNext() }
        } else if candidates.count > 1 || (candidates.count == 1 && model.runningID == nil) {
            prominent(model.runningID == nil ? (candidates.count > 1 ? "Обработать все (\(candidates.count))" : "Обработать") : "Добавить в очередь (\(candidates.count))") {
                model.enqueue(candidates.map(\.id))
            }
        }
    }

    private func prominent(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity) }
            .buttonStyle(.glassProminent).controlSize(.extraLarge)
    }

    private func canDelete(_ item: FilmItem) -> Bool { model.runningID != item.id && model.testID != item.id }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Text("25 → 120").font(.system(size: 64, weight: .semibold, design: .rounded)).monospacedDigit()
            Text("Добавьте фильмы, и приложение дорисует недостающие кадры прямо на iPhone.")
                .font(.title3).foregroundStyle(.secondary)
            if !EngineSupport.isSupported {
                Label("Это устройство не поддерживает движок Apple", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Spacer()
            HStack(spacing: 12) {
                Button { sheet = .files } label: { Label("Файлы", systemImage: "folder").frame(maxWidth: .infinity) }
                Button { sheet = .photos } label: { Label("Фото", systemImage: "photo").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.glass).controlSize(.large)
            Button { sheet = .link } label: { Label("По ссылке", systemImage: "link").frame(maxWidth: .infinity) }
                .buttonStyle(.glass).controlSize(.large)
            Text("MKV, AVI, MP4, MOV, WMV, TS, WebM, FLV, VOB и другие. Можно выбрать сразу несколько.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
    }
}

private struct FilmRow: View {
    @Environment(AppModel.self) private var model
    let item: FilmItem

    var body: some View {
        HStack(spacing: 14) {
            Poster(item: item)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.headline).lineLimit(2)
                if let source = item.source {
                    Text("\(source.duration.clock) · \(min(source.width, source.height))p\(source.hdr ? " HDR" : "") · \(source.fps.formatted(.number.precision(.fractionLength(0...2)))) fps")
                        .font(.subheadline).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                status
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var status: some View {
        switch model.state(of: item) {
        case .waiting: line("Ждёт подготовки")
        case .preparing(let fraction): bar("Готовлю файл", fraction)
        case .failed: line("Файл не открылся", .orange)
        case .ready: if item.error != nil { line("Обработка не удалась", .orange) } else { EmptyView() }
        case .testing: bar("Тест", model.progress.fraction)
        case .tested: line("Тест готов")
        case .queued(let place): line(model.runningID == nil ? "В очереди, \(place)-й" : "В очереди, \(place - 1)-й")
        case .running:
            let s = model.filmStatus
            bar(s.stage == .joining ? "Склеиваю" : model.filmPaused ? "Пауза" : s.eta.isFinite ? "Осталось \(s.eta.clock)" : "Обрабатываю", s.fraction)
        case .unfinished(let job): bar(item.error == nil ? "Не закончен" : "Остановлен из-за ошибки", job.fraction)
        case .done(let result): line("Готов, \(result.fps) fps · \(result.fileSize.megabytes)", .green)
        }
    }

    private func line(_ text: String, _ color: Color = .secondary) -> some View {
        Text(text).font(.subheadline).foregroundStyle(color).monospacedDigit().lineLimit(1)
    }

    private func bar(_ text: String, _ fraction: Double) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                line(text)
                Spacer()
                line(fraction.formatted(.percent.precision(.fractionLength(0))))
            }
            ProgressView(value: min(max(fraction, 0), 1))
        }
    }
}

private struct Poster: View {
    let item: FilmItem?
    @State private var image: UIImage?

    var body: some View {
        RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.08))
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: "film").foregroundStyle(.secondary) }
            }
            .frame(width: 112, height: 72)
            .clipShape(.rect(cornerRadius: 8))
            .task(id: item?.source?.url) { await load() }
            .accessibilityHidden(true)
    }

    private func load() async {
        guard let item, item.source != nil else { return }
        // Обложка появляется чуть позже самого фильма.
        for _ in 0..<20 where !Task.isCancelled {
            if let found = UIImage(contentsOfFile: item.posterURL.path) { image = found; return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }
}

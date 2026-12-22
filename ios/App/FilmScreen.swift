import SwiftUI

struct FilmScreen: View {
    @Environment(AppModel.self) private var model
    let item: FilmItem
    @State private var confirmStop = false
    @State private var stopping = false

    var body: some View {
        let s = model.filmStatus
        VStack(alignment: .leading, spacing: 24) {
            if waiting > 0 { Text("После него в очереди: \(waiting)").foregroundStyle(.secondary).monospacedDigit() }
            Spacer()
            Text(s.fraction, format: .percent.precision(.fractionLength(1)))
                .font(.system(size: 72, weight: .semibold, design: .rounded))
                .monospacedDigit().minimumScaleFactor(0.5).lineLimit(1)
            ProgressView(value: s.fraction)
            if let notice { Label(notice.text, systemImage: notice.icon).foregroundStyle(notice.color) }
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                if s.stage == .joining {
                    row("Этап", "склеиваю сегменты")
                } else {
                    row("Кадр", "\(s.framesDone) из \(s.totalFrames)")
                    row("Сегмент", "\(s.segment)")
                    row("Скорость", s.speed > 0 ? String(format: "%.1f к/с", s.speed) : "запуск движка…")
                    row("Осталось", s.eta.clock)
                }
                GridRow {
                    Text("Нагрев").foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Circle().fill(model.thermal.color).frame(width: 10, height: 10)
                        Text(model.thermal.title)
                    }
                }
                row("Память", "\(s.footprint.megabytes), свободно \(s.available.megabytes)")
            }
            .monospacedDigit()
            Spacer()
            if s.stage == .frames {
                Text("Держите приложение на экране: свёрнутым приложениям iPhone не даёт GPU. Сделанное сохраняется.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button { model.watch(item.id) } label: {
                Label(canWatch ? "Смотреть" : "Смотреть можно после первого сегмента", systemImage: "play.fill")
                    .font(.headline).foregroundStyle(canWatch ? .black : .secondary).frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent).controlSize(.extraLarge).disabled(!canWatch)
            HStack(spacing: 12) {
                Button { model.togglePause() } label: {
                    Label(model.filmPaused ? "Продолжить" : "Пауза", systemImage: model.filmPaused ? "play.fill" : "pause.fill").frame(maxWidth: .infinity)
                }
                .disabled(s.stage == .joining)
                Button { confirmStop = true } label: { Text(stopping ? "Сохраняю…" : "Остановить").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.glass).controlSize(.extraLarge).disabled(stopping)
        }
        .padding(24)
        .confirmationDialog("Остановить обработку?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button(waiting > 0 ? "Остановить всю очередь" : "Остановить") { stopping = true; model.stopFilm(andContinue: false) }
            if waiting > 0 { Button("Перейти к следующему фильму") { stopping = true; model.stopFilm(andContinue: true) } }
        } message: { Text("Готовые кадры сохранятся, продолжить можно позже.") }
    }

    private var canWatch: Bool { (model.jobs[item.id]?.framesDone ?? 0) > 0 }
    private var waiting: Int { model.queue.filter { $0 != item.id }.count }

    private var notice: (text: String, icon: String, color: Color)? {
        switch model.filmState {
        case .running: nil
        case .paused: ("Пауза", "pause.circle", .secondary)
        case .cooling: ("iPhone горячий, работаю с паузами", "thermometer.medium", .orange)
        case .overheated: ("Перегрев. Обработка продолжится сама, когда iPhone остынет", "thermometer.high", .red)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow { Text(title).foregroundStyle(.secondary); Text(value) }
    }
}

struct UnfinishedScreen: View {
    @Environment(AppModel.self) private var model
    let item: FilmItem
    let job: FilmJob
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Text(job.fraction, format: .percent.precision(.fractionLength(1)))
                .font(.system(size: 72, weight: .semibold, design: .rounded)).monospacedDigit()
            Text("Фильм не закончен").font(.title2.weight(.semibold))
            Text("Готово \(job.framesDone) кадров из \(job.totalFrames), \(job.options.fps) fps")
                .foregroundStyle(.secondary).monospacedDigit()
            if let error = item.error { Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.orange) }
            Spacer()
            Button { model.enqueue([item.id]) } label: { Text(model.isBusy ? "В очередь" : "Продолжить").font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity) }
                .buttonStyle(.glassProminent)
            if job.framesDone > 0 {
                Button { model.watch(item.id) } label: { Label("Смотреть готовое", systemImage: "play.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(.glass)
            }
            Button(role: .destructive) { confirmDelete = true } label: { Text("Удалить прогресс").frame(maxWidth: .infinity) }
                .buttonStyle(.glass)
        }
        .controlSize(.extraLarge)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
        .confirmationDialog("Удалить готовые кадры?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { model.deleteResult(item.id) }
        }
    }
}

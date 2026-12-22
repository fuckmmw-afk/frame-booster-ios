import SwiftUI

struct ProcessingScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let p = model.progress
        VStack(alignment: .leading, spacing: 28) {
            Spacer()
            Text(p.fraction, format: .percent.precision(.fractionLength(0)))
                .font(.system(size: 84, weight: .semibold, design: .rounded))
                .monospacedDigit().contentTransition(.numericText())
            ProgressView(value: p.fraction)
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                row("Кадр", "\(p.frame) из \(p.totalFrames)")
                row("Скорость", p.speed > 0 ? String(format: "%.1f к/с", p.speed) : "запуск движка…")
                row("Осталось", p.eta.clock)
                GridRow {
                    Text("Нагрев").foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Circle().fill(model.thermal.color).frame(width: 10, height: 10)
                        Text(model.thermal.title)
                    }
                }
                row("Память", "\(p.footprint.megabytes), свободно \(p.available.megabytes)")
            }
            .monospacedDigit()
            Spacer()
            Text("Не сворачивайте приложение: работа в фоне появится в следующей версии.")
                .font(.footnote).foregroundStyle(.secondary)
            Button { model.cancel() } label: { Text("Остановить").frame(maxWidth: .infinity) }
                .buttonStyle(.glass).controlSize(.extraLarge)
        }
        .padding(24)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }
}

import SwiftUI

struct SettingsScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section {
                    Picker("Режим", selection: $model.quality) {
                        Text("Качество").tag(true)
                        Text("Быстро").tag(false)
                    }
                    slider("Длина теста", "\(Int(model.testLength)) с", $model.testLength, 5...60, 5)
                } header: { Text("Интерполяция") }

                Section {
                    Toggle("Битрейт автоматически", isOn: $model.autoBitrate)
                    if !model.autoBitrate {
                        slider("Битрейт", "\(Int(model.megabits)) Мбит/с", $model.megabits, 5...200, 5)
                    }
                } header: { Text("Файл") } footer: {
                    Text("Автоматически — высокое качество: около 37 Мбит/с для 1080p и 149 Мбит/с для 4K при 120 fps.")
                }

                Section {
                    slider("Перезапуск движка", model.recycleEvery == 0 ? "только при нехватке" : "каждые \(Int(model.recycleEvery)) кадров",
                           $model.recycleEvery, 0...6000, 300)
                    Toggle("Не гасить экран", isOn: $model.keepAwake)
                } header: { Text("Работа") } footer: {
                    Text("Перезапуск должен возвращать память, которую накапливает движок Apple. Помогает ли он на вашем iPhone, видно в журнале.")
                }

                Section {
                    NavigationLink("Журнал") { LogScreen() }
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }

    private func slider(_ title: String, _ value: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: value).monospacedDigit()
            Slider(value: binding, in: range, step: step).accessibilityLabel(title)
        }
    }
}

struct LogScreen: View {
    @State private var text = ""
    @State private var copied = false

    var body: some View {
        ScrollView {
            Text(text).font(.caption.monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle("Журнал")
        .toolbar {
            Button(copied ? "Скопировано" : "Копировать", systemImage: copied ? "checkmark" : "doc.on.doc") {
                UIPasteboard.general.string = text
                copied = true
            }
            Button("Очистить", systemImage: "trash") { RunLog.shared.clear(); load() }
        }
        .onAppear(perform: load)
    }

    private func load() {
        let log = RunLog.shared.text
        text = EngineSupport.report + "\n\n" + (log.isEmpty ? "Обработок пока не было." : log)
        copied = false
    }
}

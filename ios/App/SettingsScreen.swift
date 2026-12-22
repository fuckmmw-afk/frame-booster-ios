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
                    Toggle("Не смешивать склейки", isOn: $model.detectCuts)
                    if model.detectCuts {
                        slider("Порог склейки", model.cutThreshold.formatted(.number.precision(.fractionLength(2))), $model.cutThreshold, 0.2...0.9, 0.05)
                    }
                } header: { Text("Смена сцен") } footer: {
                    Text("Меньше порог — больше склеек найдётся, но резкое движение может посчитаться склейкой и дёрнуться. Найденные склейки теста есть в журнале.")
                }

                Section {
                    Toggle("Битрейт автоматически", isOn: $model.autoBitrate)
                    if model.autoBitrate {
                        Picker("Качество файла", selection: $model.bitrateQuality) {
                            Text("Высокое").tag(1.0)
                            Text("Среднее").tag(0.5)
                            Text("Компактное").tag(0.25)
                        }
                    } else {
                        slider("Битрейт", "\(Int(model.megabits)) Мбит/с", $model.megabits, 5...200, 5)
                    }
                } header: { Text("Файл") } footer: {
                    Text("При 120 fps высокое качество — около 37 Мбит/с для 1080p и 149 Мбит/с для 4K. Среднее вдвое меньше, компактное вчетверо.")
                }

                Section {
                    slider("Перезапуск движка", model.recycleEvery == 0 ? "только при нехватке" : "каждые \(Int(model.recycleEvery)) кадров",
                           $model.recycleEvery, 0...6000, 300)
                    slider("Сегмент фильма", "\(Int(model.segmentSeconds)) с", $model.segmentSeconds, 10...120, 10)
                    Toggle("Не гасить экран", isOn: $model.keepAwake)
                } header: { Text("Работа") } footer: {
                    Text("Перезапуск возвращает память, которую накапливает движок Apple. После каждого сегмента прогресс сохраняется; при вылете теряется только текущий. Чем короче сегмент, тем раньше его можно смотреть.")
                }

                Section {
                    Toggle("Сразу начинать следующий фильм", isOn: $model.autoNext)
                    Picker("Перекодирование старых форматов", selection: $model.importQuality) {
                        Text("Максимум").tag(2.0)
                        Text("Высокое").tag(1.0)
                        Text("Компактно").tag(0.5)
                    }
                } header: { Text("Библиотека") } footer: {
                    Text("Перекодируются только форматы, которые iPhone не декодирует сам: Xvid, WMV, MPEG-2, VP8 и другие. H.264 и HEVC из MKV копируются как есть.")
                }

                Section {
                    NavigationLink("О приложении") { AboutScreen() }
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

struct AboutScreen: View {
    var body: some View {
        ScrollView {
            Text("""
            Smooth — форк frame-booster (WebberningMoney), лицензия MIT.

            Чтение видеоформатов: библиотеки FFmpeg 8.0.4 (libavformat, libavcodec, libavfilter, libswscale, libswresample, libavutil), лицензия GNU LGPL 2.1 или новее. Исходный код FFmpeg: ffmpeg.org. Исходный код приложения и скрипт сборки FFmpeg: github.com/fuckmmw-afk/frame-booster-ios.
            """)
            .font(.callout).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle("О приложении")
    }
}

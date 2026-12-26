import SwiftUI
import SmoothCore

struct LinkImportScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var message: String?
    @State private var download: Task<Void, Never>?
    private struct Page: Identifiable {
        let id = UUID()
        let url: URL
    }
    @State private var browser: Page?
    @State private var status = "Загружаю…"
    @State private var files = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://", text: Binding(get: { address }, set: { address = $0; message = nil }), axis: .vertical)
                        .lineLimit(1...4).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(download != nil)
                } footer: {
                    Text("Вставьте HTTPS-ссылку на файл или открытую запись M3U8. Для сайтов с плеером откройте браузер и запустите видео. Браузер сохраняет данные сайтов. Очистка и режим без поиска для проверок сайта доступны в меню «…». Перед обработкой файл загрузится целиком.")
                }
                if let message { Text(message) }
                if download != nil {
                    ProgressView(status)
                    Button("Остановить", role: .destructive) { download?.cancel() }
                } else {
                    Button("Загрузить", action: start).disabled(address.isEmpty)
                    Button("Открыть в браузере", systemImage: "safari") {
                        do { browser = Page(url: try VideoLink.parse(address)) }
                        catch { message = error.localizedDescription }
                    }.disabled(address.isEmpty)
                    Button("Выбрать из Файлов") { files = true }
                }
            }
            .navigationTitle("По ссылке")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { download?.cancel(); dismiss() }
                }
            }
            .fullScreenCover(item: $browser) { page in
                VideoBrowser(url: page.url) { link in
                    address = link.absoluteString
                    message = "Проверьте ссылку и нажмите «Загрузить»."
                    browser = nil
                }
            }
            .sheet(isPresented: $files) {
                FileVideoPicker { urls in
                    model.addFiles(urls)
                    dismiss()
                }
            }
        }
        .onDisappear { download?.cancel() }
    }

    private func validate(_ file: URL) async throws {
        status = "Проверяю видеодорожку…"
        do {
            try Task.checkCancellation()
            let hasVideo = await Task.detached(priority: .userInitiated) { mp_has_video(file.path) != 0 }.value
            try Task.checkCancellation()
            guard hasVideo else {
                throw AppError("В загруженном файле нет доступной видеодорожки. Файл удалён. Выберите другой источник в плеере.")
            }
        } catch {
            WorkFiles.remove(file)
            throw error
        }
    }

    private func start() {
        message = nil
        status = "Загружаю…"
        download = Task { @MainActor in
            defer { download = nil }
            do {
                let url = try VideoLink.parse(address)
                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }
                let (temp, response) = try await session.download(from: url, delegate: HTTPSRedirects())
                defer { try? FileManager.default.removeItem(at: temp) }
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, let final = http.url else { throw VideoLink.Problem.invalid }
                _ = try VideoLink.parse(final.absoluteString)
                guard http.statusCode == 200 else { throw VideoLink.Problem.http(http.statusCode) }
                let mime = http.mimeType?.lowercased() ?? ""
                if ["text/html", "application/xhtml+xml"].contains(mime) {
                    let found = try await pageSource(temp, relativeTo: final)
                    try Task.checkCancellation()
                    address = found.absoluteString
                    message = "На странице найдена ссылка. Проверьте адрес и нажмите «Загрузить»."
                    return
                }
                if try HLSImport.matches(temp, url: final, mime: mime) {
                    let file = try await HLSImport.save(temp, base: final, session: session) { status = $0 }
                    try await validate(file)
                    let title = final.deletingPathExtension().lastPathComponent
                    model.add(file, name: (title.isEmpty ? "Видео" : title) + "." + file.pathExtension)
                    dismiss()
                    return
                }
                var name = http.suggestedFilename ?? final.lastPathComponent
                let ext: String
                if ["application/octet-stream", ""].contains(mime),
                   let reader = try? FileHandle(forReadingFrom: temp) {
                    defer { try? reader.close() }
                    let header = try reader.read(upToCount: 8) ?? Data()
                    if header.dropFirst(4).elementsEqual("ftyp".utf8) { ext = "mp4" }
                    else { ext = try VideoLink.fileExtension(mime: mime, name: name) }
                } else {
                    ext = try VideoLink.fileExtension(mime: mime, name: name)
                }
                if final.lastPathComponent.isEmpty || name.isEmpty {
                    name = (final.host ?? "Видео") + "." + ext
                }
                let file = try WorkFiles.new(name: "source." + ext)
                do { try FileManager.default.moveItem(at: temp, to: file) }
                catch { WorkFiles.remove(file); throw error }
                try await validate(file)
                model.add(file, name: name.isEmpty ? file.lastPathComponent : name)
                dismiss()
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}

final class HTTPSRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let allowed = (try? VideoLink.parse(request.url?.absoluteString ?? "")) != nil
        completionHandler(allowed ? request : nil)
    }
}

private func pageSource(_ temp: URL, relativeTo final: URL) async throws -> URL {
    let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard size > 0, size <= 4_000_000 else { throw VideoLink.Problem.page }
    let data = try Data(contentsOf: temp)
    guard let value = data.withUnsafeBytes({ bytes in
        smooth_video_source(bytes.bindMemory(to: CChar.self).baseAddress, Int32(bytes.count))
    }) else { throw VideoLink.Problem.page }
    defer { free(value) }
    let found = try VideoLink.parse(String(cString: value), relativeTo: final)
    guard found != final else { throw VideoLink.Problem.page }
    return found
}

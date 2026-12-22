import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PhotoVideoPicker: UIViewControllerRepresentable {
    let onPick: ([NSItemProvider]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .videos
        configuration.selectionLimit = 0   // сколько угодно
        configuration.preferredAssetRepresentationMode = .current   // оригинал, без перекодирования
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPick) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: ([NSItemProvider]) -> Void
        init(_ onPick: @escaping ([NSItemProvider]) -> Void) { self.onPick = onPick }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            if !results.isEmpty { onPick(results.map(\.itemProvider)) }
        }
    }

    static func load(_ provider: NSItemProvider, onProgress: @escaping (Progress) -> Void) async throws -> (URL, String) {
        let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .movie) == true } ?? UTType.movie.identifier
        return try await withCheckedThrowingContinuation { done in
            onProgress(provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                // Временный файл исчезнет после выхода из замыкания, поэтому забираем его сразу.
                done.resume(with: Result {
                    guard let url else { throw error ?? AppError("файл не получен") }
                    return (try WorkFiles.take(url), url.lastPathComponent)
                })
            })
        }
    }
}

struct FileVideoPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Любые файлы: MKV, AVI и прочие iOS видео не считает и сделала бы их серыми. asCopy: файл из iCloud сначала скачается.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(_ onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onPick(urls) }
    }
}

struct FileExporter: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

typealias PickedVideo = Result<(url: URL, name: String), Error>

struct PhotoVideoPicker: UIViewControllerRepresentable {
    let onProgress: (Progress?) -> Void
    let onPick: (PickedVideo) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .videos
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current   // оригинал, без перекодирования
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: PhotoVideoPicker
        init(_ parent: PhotoVideoPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider else { return }
            let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .movie) == true } ?? UTType.movie.identifier
            let onPick = parent.onPick
            let progress = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                // Временный файл исчезнет после выхода из замыкания, поэтому забираем его сразу.
                let picked: PickedVideo = Result {
                    guard let url else { throw error ?? AppError("Фото не отдали файл.") }
                    let copy = try WorkFiles.new(name: url.lastPathComponent)
                    do { try FileManager.default.moveItem(at: url, to: copy) }
                    catch { try FileManager.default.copyItem(at: url, to: copy) }
                    return (copy, url.lastPathComponent)
                }
                DispatchQueue.main.async { onPick(picked) }
            }
            parent.onProgress(progress)
        }
    }
}

struct FileVideoPicker: UIViewControllerRepresentable {
    let onPick: (PickedVideo) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // asCopy: файл из iCloud сначала скачается целиком.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (PickedVideo) -> Void
        init(_ onPick: @escaping (PickedVideo) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPick(Result {
                let copy = try WorkFiles.new(name: url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: copy)
                return (copy, url.lastPathComponent)
            })
        }
    }
}

struct FileExporter: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

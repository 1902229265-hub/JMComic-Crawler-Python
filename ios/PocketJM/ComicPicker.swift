import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum ComicSelection: String, Identifiable {
    case file, folder
    var id: String { rawValue }
}

// One immutable selection per presentation. Use open-in-place so large provider
// files aren't copied twice. Shelf.importFile owns the security scope and file coordination.
struct ComicPicker: UIViewControllerRepresentable {
    let kind: ComicSelection
    let finish: (Result<URL, Error>?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        Self.controller(kind, delegate: context.coordinator)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor static func controller(_ kind: ComicSelection, delegate: Coordinator) -> UIDocumentPickerViewController {
        // Some providers report CBZ as generic data or a dynamic type.
        let types: [UTType] = kind == .folder ? [.folder] : [.item]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        picker.allowsMultipleSelection = false
        #if targetEnvironment(simulator)
        if kind == .file, let directory = PickerFixtures.directory { picker.directoryURL = directory }
        #endif
        picker.delegate = delegate
        return picker
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var finish: ((Result<URL, Error>?) -> Void)?
        init(_ finish: @escaping (Result<URL, Error>?) -> Void) { self.finish = finish }
        private func complete(_ result: Result<URL, Error>?) {
            let callback = finish
            finish = nil
            callback?(result)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete(nil) }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard urls.count == 1, let url = urls.first, url.isFileURL else {
                complete(.failure(Issue("未取得本地文件，请先在「文件」中下载后重试")))
                return
            }
            complete(.success(url))
        }
    }

    #if targetEnvironment(simulator)
    @MainActor static func smoke(_ url: URL) throws -> URL {
        var events = 0
        var selected: Result<URL, Error>?
        let handler = Coordinator { events += 1; selected = $0 }
        let picker = controller(.file, delegate: handler)
        picker.delegate?.documentPicker?(picker, didPickDocumentsAt: [url])
        picker.delegate?.documentPickerWasCancelled?(picker)
        guard events == 1, let selected, try selected.get() == url else { throw Issue("File selection failed") }
        let cancel = Coordinator { if $0 == nil { events += 1 } }
        let folder = controller(.folder, delegate: cancel)
        folder.delegate?.documentPickerWasCancelled?(folder)
        guard events == 2 else { throw Issue("Picker cancellation failed") }
        return try selected.get()
    }
    #endif
}

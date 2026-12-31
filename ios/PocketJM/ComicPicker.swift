import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum ComicSelection: String {
    case file, folder

    var emptyMessage: String {
        self == .file ? "未选中可导入的文件，请选择 ZIP、CBZ 或 PDF。" : "未选中图片文件夹，请选择包含漫画图片的目录。"
    }

    func check(isDirectory: Bool) throws {
        if self == .file && isDirectory { throw Issue("选中的是文件夹，请使用“导入图片文件夹”") }
        if self == .folder && !isDirectory { throw Issue("选中的是文件，请使用“导入文件”") }
    }
}

// A separate identity and a frozen configuration even for two consecutive file sheets.
struct PickerRequest: Identifiable {
    let id = UUID()
    let started = Date()
    let kind: ComicSelection
    let asCopy: Bool
    let types: [UTType]

    init(_ kind: ComicSelection, copyFiles: Bool = true, compatibility: Bool = false) {
        self.kind = kind
        asCopy = kind == .file && copyFiles
        if kind == .folder {
            types = [.folder]
        } else {
            let cbz = UTType(importedAs: "app.pocketjm.reader.cbz", conformingTo: .zip)
            var files: [UTType] = [.zip, .pdf, cbz]
            // Other readers may have registered their own CBZ UTI.
            for type in UTType.types(tag: "cbz", tagClass: .filenameExtension, conformingTo: .data)
                where type != .data && !files.contains(type) {
                files.append(type)
            }
            if compatibility { files.append(.data) }
            types = files
        }
    }

    var description: String {
        let source = kind == .file ? "导入文件" : "导入图片文件夹"
        return "\(source) · asCopy=\(asCopy) · allowedContentTypes=\(types.map(\.identifier).joined(separator: ", "))"
    }
}

// System copies happen before didPickDocumentsAt. UIKit supplies no byte count
// while waiting, so show the real wait time, never an estimated percentage.
struct PickerSheet: View {
    let request: PickerRequest
    let diagnostics: PickerDiagnostics
    let finish: (Result<URL, Error>?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if request.asCopy { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.kind == .folder ? "请选择图片文件夹" : "请选择 ZIP、CBZ 或 PDF")
                        .font(.callout.bold())
                        .accessibilityIdentifier("picker." + request.kind.rawValue)
                    if request.asCopy {
                        Text("选中后系统将复制文件，大文件请稍候。").font(.caption).foregroundStyle(.secondary)
                    } else if request.kind == .file {
                        Text("原地读取").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if request.asCopy {
                    Text(request.started, style: .timer).font(.caption.monospacedDigit()).fixedSize()
                }
            }.padding(.horizontal).padding(.vertical, 10)
            Divider()
            ComicPicker(request: request, diagnostics: diagnostics, finish: finish)
        }
    }
}

struct ComicPicker: UIViewControllerRepresentable {
    let request: PickerRequest
    let diagnostics: PickerDiagnostics
    let finish: (Result<URL, Error>?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = Self.controller(request, delegate: context.coordinator)
        // Record the exact immutable arguments supplied to UIKit. Publish only
        // after the SwiftUI view update, without inspecting the user's files.
        let configuration = "系统选择器已创建 · \(request.description) · 兼容类型=\(request.types.contains(.data))"
        Task { @MainActor in diagnostics.record(request.id, configuration) }
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor static func controller(_ request: PickerRequest, delegate: Coordinator) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: request.types, asCopy: request.asCopy)
        picker.allowsMultipleSelection = false
        #if targetEnvironment(simulator)
        if request.kind == .file, let directory = PickerFixtures.directory { picker.directoryURL = directory }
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
            guard urls.count == 1, let url = urls.first else {
                complete(.failure(Issue("系统返回 \(urls.count) 项，请一次选择一个文件或图片文件夹")))
                return
            }
            guard url.isFileURL else {
                complete(.failure(Issue("未取得本地文件，请先在「文件」中下载后重试")))
                return
            }
            complete(.success(url))
        }
    }

    #if targetEnvironment(simulator)
    @MainActor static func smoke(_ url: URL) throws -> URL {
        let files = PickerRequest(.file)
        let original = PickerRequest(.file, copyFiles: false, compatibility: true)
        let folders = PickerRequest(.folder, compatibility: true)
        guard files.asCopy, !original.asCopy, !folders.asCopy, files.id != original.id,
              files.types.contains(.zip), files.types.contains(.pdf),
              files.types.contains(where: { $0.identifier == "app.pocketjm.reader.cbz" }),
              !files.types.contains(.item), !files.types.contains(.folder), !files.types.contains(.data),
              original.types.contains(.data), folders.types == [.folder] else { throw Issue("Picker type isolation failed") }
        try files.kind.check(isDirectory: false)
        try folders.kind.check(isDirectory: true)
        guard (try? files.kind.check(isDirectory: true)) == nil,
              (try? folders.kind.check(isDirectory: false)) == nil else {
            throw Issue("Mismatched picker result accepted")
        }
        let redacted = PickerDiagnostics.reason(Issue("无法访问文件：/private/example.zip"))
        guard redacted == "无法访问文件" else { throw Issue("Import log contains provider details") }
        var events = 0
        var selected: Result<URL, Error>?
        let handler = Coordinator { events += 1; selected = $0 }
        let picker = controller(files, delegate: handler)
        picker.delegate?.documentPicker?(picker, didPickDocumentsAt: [url])
        picker.delegate?.documentPickerWasCancelled?(picker)
        guard events == 1, let selected, try selected.get() == url else { throw Issue("File selection failed") }
        let cancel = Coordinator { if $0 == nil { events += 1 } }
        let folder = controller(folders, delegate: cancel)
        folder.delegate?.documentPickerWasCancelled?(folder)
        guard events == 2 else { throw Issue("Picker cancellation failed") }
        var emptyRejected = false
        let empty = Coordinator { result in
            if case .failure? = result { emptyRejected = true }
        }
        let emptyPicker = controller(files, delegate: empty)
        emptyPicker.delegate?.documentPicker?(emptyPicker, didPickDocumentsAt: [])
        guard emptyRejected else { throw Issue("Empty picker result was ignored") }
        return try selected.get()
    }
    #endif
}

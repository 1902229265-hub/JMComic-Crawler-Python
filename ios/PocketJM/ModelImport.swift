import SwiftUI
import UniformTypeIdentifiers
import ZIPFoundation
import CryptoKit

struct ModelPicker: UIViewControllerRepresentable {
    let result: (URL?) -> Void
    func makeCoordinator() -> Delegate { Delegate(result) }
    func makeUIViewController(context:Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes:[.item],asCopy:true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker:UIDocumentPickerViewController,context:Context) {}
    final class Delegate:NSObject,UIDocumentPickerDelegate {
        let result:(URL?) -> Void
        init(_ result:@escaping (URL?) -> Void) { self.result = result }
        func documentPickerWasCancelled(_ controller:UIDocumentPickerViewController) { result(nil) }
        func documentPicker(_ controller:UIDocumentPickerViewController,didPickDocumentsAt urls:[URL]) {
            result(urls.first)
        }
    }
}

enum ModelImport {
    static func read(_ url:URL) throws -> Set<Weights> {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access {url.stopAccessingSecurityScopedResource()} }
        let ext = url.pathExtension.lowercased()
        guard ["zip","onnx"].contains(ext) else {throw Issue("请选择模型 ZIP 包或 ONNX 文件。")}
        let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard (1...160000000).contains(size) else {throw Issue("文件为空或超过 160 MB。")}
        var files = [Weights:Data]()
        func verify(_ data:Data) throws {
            let digest = SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
            guard let model = [Weights.paint,.scale].first(where:{$0.digest == digest}) else {
                throw Issue("文件与本版模型不匹配，请使用 Pocket JM 模型包。")
            }
            files[model] = data
        }
        if ext == "zip" {
            let zip = try Archive(url:url,accessMode:.read)
            let items = zip.filter { $0.type == .file && $0.path.lowercased().hasSuffix(".onnx") && !$0.path.contains("__MACOSX") }
            guard (1...2).contains(items.count) else {throw Issue("请选择含有 1 或 2 个 ONNX 文件的模型 ZIP 包。")}
            for item in items {
                try Task.checkCancellation()
                guard item.uncompressedSize <= 70000000 else {throw Issue("模型大小不符。")}
                var data = Data()
                let crc = try zip.extract(item) { part in
                    try Task.checkCancellation()
                    guard data.count + part.count <= 70000000 else {throw Issue("解压文件过大。")}
                    data.append(part)
                }
                guard crc == item.checksum else {throw Issue("ZIP 文件已损坏，请重新下载。")}
                try verify(data)
            }
        } else {
            try verify(Data(contentsOf:url,options:.mappedIfSafe))
        }
        for (model,data) in files where !model.bundled {
            try model.saveVerified(data)
        }
        return Set(files.keys)
    }
}

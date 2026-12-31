#if targetEnvironment(simulator)
import UIKit
import Darwin

// No delegate injection. Only create exports and point the native picker to their folder.
enum PickerFixtures {
    static var directory: URL? {
        guard ProcessInfo.processInfo.arguments.contains("--picker-fixtures") else { return nil }
        return FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("PJExports",isDirectory:true)
    }
    @MainActor static func prepareIfRequested() async throws {
        guard let directory else { return }
        let fm = FileManager.default
        try fm.createDirectory(at:directory,withIntermediateDirectories:true)
        for (offset,ext) in ["cbz","zip","pdf"].enumerated() {
            let title = "PJTest" + ext.uppercased()
            let dest = directory.appendingPathComponent(title).appendingPathExtension(ext)
            if fm.fileExists(atPath:dest.path) { continue }
            var book = try Shelf.create(title)
            defer { try? fm.removeItem(at:book.folder) }
            for i in 0..<12 {
                let pixels = UIGraphicsImageRenderer(size:CGSize(width:48,height:64)).pngData { context in
                    UIColor(red:CGFloat(offset+1)/4,green:CGFloat(i+1)/16,blue:0.5,alpha:1).setFill()
                    context.fill(CGRect(x:0,y:0,width:48,height:64))
                }
                try book.validateAndStore(pixels,at:i)
                book.count += 1
            }
            let output = try (ext == "pdf" ? book.pdf() : book.imageArchive(cbz:ext == "cbz"))
            defer { try? fm.removeItem(at:output.deletingLastPathComponent()) }
            try fm.copyItem(at:output,to:dest)
        }
        try await Task.detached(priority: .userInitiated) {
            try makeLargeZIP(in: directory)
        }.value
    }

    // A real exported book, not a small ZIP with trailing padding. The app's
    // export uses stored PNGs, so 12 RGB images total about 79.6 decimal MB.
    private static func makeLargeZIP(in directory: URL) throws {
        let title = "PJLargeZIP"
        let destination = directory.appendingPathComponent(title + ".zip")
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { return }
        let width = 1600, height = 1382
        var rgb = Data(count: width * height * 3)
        rgb.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            if let base = bytes.baseAddress { arc4random_buf(base, bytes.count) }
        }
        guard let provider = CGDataProvider(data: rgb as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                                  bitsPerPixel: 24, bytesPerRow: width * 3,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let png = UIImage(cgImage: image).pngData() else { throw Issue("无法生成大文件测试图片") }
        var book = try Shelf.create(title)
        defer { try? fm.removeItem(at: book.folder) }
        for index in 0..<12 {
            try book.validateAndStore(png, at: index)
            book.count += 1
        }
        let archive = try book.imageArchive(cbz: false)
        defer { try? fm.removeItem(at: archive.deletingLastPathComponent()) }
        let bytes = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (75_000_000...86_000_000).contains(bytes) else { throw Issue("大文件测试样本尺寸异常 \(bytes)") }
        print("Large ZIP fixture: \(bytes) bytes")
        try fm.copyItem(at: archive, to: destination)
    }
}
#endif

#if targetEnvironment(simulator)
import UIKit

// No delegate injection. Only create exports and point the native picker to their folder.
enum PickerFixtures {
    static var directory: URL? {
        guard ProcessInfo.processInfo.arguments.contains("--picker-fixtures") else { return nil }
        return FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("PJExports",isDirectory:true)
    }
    @MainActor static func prepareIfRequested() throws {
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
    }
}
#endif

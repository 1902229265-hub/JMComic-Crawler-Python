import SwiftUI
import ZIPFoundation
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import UIKit

struct Issue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
private struct ComicManifest: Codable {
    struct Page: Codable {
        let path: String
        let sha256: String
    }
    let version: Int
    let title: String
    let pages: [Page]
    static let filename = "pocketjm.json"
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct Book: Identifiable, Codable {
    let id: UUID
    let title: String
    var count: Int
    var pendingCode:String? = nil
    var missing:[Int]? = nil
    var warning:String? = nil
    var contentDigest:String? = nil
    var folder: URL { Shelf.root.appendingPathComponent(id.uuidString) }
    var key: String { "page." + id.uuidString }
    func page(_ n: Int) -> URL { folder.appendingPathComponent(String(n)) }
    func validate(_ data: Data, at index: Int) throws {
        guard data.count <= 33554432,
              let source = CGImageSourceCreateWithData(data as CFData,nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let fields = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w = fields[kCGImagePropertyPixelWidth] as? Int,
              let h = fields[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 32000000 / h,
              CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:64] as CFDictionary) != nil
        else { throw Issue("第 \(index+1) 页无法读取或尺寸过大") }
    }
    func validateAndStore(_ data: Data, at index: Int) throws {
        try validate(data, at: index)
        try data.write(to:page(index),options:.atomic)
    }
    // The native decoder has already written this temporary image atomically.
    // Validate it before moving it into the unpublished book instead of copying all bytes again.
    func validateAndMove(_ source: URL, at index: Int) throws {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        try validate(data, at: index)
        let fm = FileManager.default
        let target = page(index)
        if fm.fileExists(atPath:target.path) { try fm.removeItem(at:target) }
        try fm.moveItem(at: source, to: target)
    }
    private var exportName: String {
        let reserved = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var name = title.components(separatedBy: reserved).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        while name.utf8.count > 180 { name.removeLast() }
        return name.isEmpty ? "PocketJM" : name
    }
    // Reject unreadable or oversized input before creating even a temporary export.
    func checkExport() throws {
        guard count > 0, pendingCode == nil, missing?.isEmpty != false else {
            throw Issue("请先补齐缺页再导出漫画")
        }
        guard count <= Shelf.maxPages else { throw Issue("超过可导回上限（2000 页），已停止导出") }
        var total = 0
        for i in 0..<count {
            try Task.checkCancellation()
            guard let size = try? page(i).resourceValues(forKeys:[.fileSizeKey]).fileSize, size > 0 else {
                throw Issue("第 \(i+1) 页缺失或无法读取，已停止导出")
            }
            guard size <= Shelf.maxPage, total <= Shelf.maxTotal - size else {
                throw Issue("超过可导回上限（单页 32 MiB、全书 1 GiB），已停止导出")
            }
            total += size
        }
    }
    func imageArchive(cbz: Bool) throws -> URL {
        try checkExport()
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("PocketJM-Export", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = directory.appendingPathComponent(exportName).appendingPathExtension(cbz ? "cbz" : "zip")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let archive = try Archive(url: url, accessMode: .create)
            var pages: [ComicManifest.Page] = []
            var total = 0
            for index in 0..<count {
                try autoreleasepool {
                    let source = page(index)
                    guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
                          let type = CGImageSourceGetType(image),
                          let ext = UTType(type as String)?.preferredFilenameExtension,
                          CGImageSourceGetStatus(image) == .statusComplete else {
                        throw Issue("第 \(index + 1) 页缺失或无法识别，已停止导出")
                    }
                    let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard size > 0, size <= Shelf.maxPage, total <= Shelf.maxTotal - size else {
                        throw Issue("漫画超出可导入的文件大小上限")
                    }
                    let data = try Data(contentsOf: source, options: .mappedIfSafe)
                    guard data.count == size else { throw Issue("导出过程中图片发生变化") }
                    try validate(data, at:index)
                    total += size
                    let entry = String(format: "%05d", index + 1) + "." + ext
                    try archive.addEntry(with: entry, fileURL: source, compressionMethod: .none)
                    pages.append(.init(path: entry, sha256: ComicManifest.digest(data)))
                }
            }
            let manifest = ComicManifest(version: 1, title: title, pages: pages)
            let manifestURL = directory.appendingPathComponent(ComicManifest.filename)
            defer { try? fm.removeItem(at: manifestURL) }
            let payload = try JSONEncoder().encode(manifest)
            guard payload.count <= Shelf.maxManifest else { throw Issue("漫画元数据超过 1 MiB，无法导回") }
            try payload.write(to: manifestURL, options: .atomic)
            try archive.addEntry(with: ComicManifest.filename, fileURL: manifestURL, compressionMethod: .none)
            return url
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
    func pdf() throws -> URL {
        try checkExport()
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("PocketJM-Export",isDirectory:true)
            .appendingPathComponent(UUID().uuidString,isDirectory:true)
        let url = directory.appendingPathComponent(exportName).appendingPathExtension("pdf")
        try fm.createDirectory(at:directory,withIntermediateDirectories:true)
        do {
            let renderer = UIGraphicsPDFRenderer(bounds:CGRect(x:0,y:0,width:612,height:792))
            var failed = false
            try renderer.writePDF(to:url) { ctx in
                for n in 0..<count {
                    autoreleasepool {
                        guard let img = UIImage(contentsOfFile:page(n).path) else { failed = true; return }
                        let box = CGRect(origin:.zero,size:img.size)
                        ctx.beginPage(withBounds:box,pageInfo:[:])
                        img.draw(in:box)
                    }
                }
            }
            guard !failed, let document = CGPDFDocument(url as CFURL), document.numberOfPages == count else { throw Issue("有页面缺失或 PDF 无法读取，已停止导出") }
            // PDF is re-rasterized on import. Its compressed size cannot predict the JPEG budget.
            var total = 0
            for number in 1...count {
                try Task.checkCancellation()
                let bytes = try autoreleasepool { try Shelf.renderPDF(document, number).count }
                guard bytes > 0, bytes <= Shelf.maxPage, total <= Shelf.maxTotal - bytes else {
                    throw Issue("PDF 导回时超过单页 32 MiB 或全书 1 GiB，已停止分享。请改用 CBZ 或 ZIP。")
                }
                total += bytes
            }
            return url
        } catch {
            try? fm.removeItem(at:directory)
            throw error
        }
    }
}
enum Shelf {
    static let root = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Books")
    static func all() -> [Book] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)) ?? []
        return dirs.compactMap { dir -> Book? in
            guard let data = try? Data(contentsOf:dir.appendingPathComponent("book.json")) else { return nil }
            return try? JSONDecoder().decode(Book.self,from:data)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    static func create(_ name: String) throws -> Book {
        let b = Book(id:UUID(),title:name,count:0)
        try FileManager.default.createDirectory(at:b.folder,withIntermediateDirectories:true)
        return b
    }
    static func commit(_ b: Book) throws {
        guard b.count > 0 else { throw Issue("没有可用页面") }
        try JSONEncoder().encode(b).write(to:b.folder.appendingPathComponent("book.json"),options:.atomic)
    }
    static let maxPages = 2000
    static let maxPage = 32 * 1024 * 1024
    static let maxTotal = 1024 * 1024 * 1024
    fileprivate static let maxManifest = 1024 * 1024
    private static let importLock = NSLock()

    private static func isImage(_ path: String) -> Bool {
        guard !path.split(separator: "/").contains(where: { $0.hasPrefix(".") || $0 == "__MACOSX" }),
              let type = UTType(filenameExtension: (path as NSString).pathExtension) else { return false }
        return type.conforms(to: .image)
    }
    private static func safePath(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.contains("\\") &&
        !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
    }
    private static func ordered(_ paths: [String], manifest: ComicManifest?) throws -> [String] {
        guard (1...maxPages).contains(paths.count), Set(paths).count == paths.count,
              paths.allSatisfy(safePath) else { throw Issue("图片数量、文件名或目录结构无效") }
        guard let manifest else { return paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
        let order = manifest.pages.map(\.path)
        guard manifest.version == 1, !manifest.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              order.count == paths.count, Set(order) == Set(paths),
              manifest.pages.allSatisfy({ $0.sha256.count == 64 }) else { throw Issue("漫画元数据与图片不一致") }
        return order
    }
    private static func importPages(paths: [String], manifest: ComicManifest?, fallbackTitle: String,
                                    allowDuplicate: Bool, read: (String) throws -> Data) throws -> Book {
        let order = try ordered(paths, manifest: manifest)
        var b = try create(manifest?.title ?? fallbackTitle)
        var total = 0
        var hashes = SHA256()
        do {
            for (index, path) in order.enumerated() {
                try Task.checkCancellation()
                try autoreleasepool {
                    let data = try read(path)
                    guard data.count > 0, data.count <= maxPage, total <= maxTotal - data.count else {
                        throw Issue("第 \(index + 1) 页或解压总大小超限")
                    }
                    let hash = ComicManifest.digest(data)
                    if let manifest, hash != manifest.pages[index].sha256 {
                        throw Issue("第 \(index + 1) 页完整性校验失败")
                    }
                    hashes.update(data: Data(hash.utf8))
                    try b.validateAndStore(data, at: index)
                    total += data.count
                    b.count += 1
                }
            }
            try Task.checkCancellation()
            b.contentDigest = hashes.finalize().map { String(format:"%02x",$0) }.joined()
            if !allowDuplicate {
                for existing in all() where existing.count == b.count && existing.id != b.id && existing.pendingCode == nil && existing.missing?.isEmpty != false {
                    try Task.checkCancellation()
                    let digest = existing.contentDigest ?? (try? digestOfBook(existing))
                    if digest == b.contentDigest { throw Issue("书架已有相同漫画，未重复导入或覆盖") }
                }
            }
            try Task.checkCancellation()
            try commit(b)
            return b
        } catch {
            try? FileManager.default.removeItem(at: b.folder)
            throw error
        }
    }
    private static func digestOfBook(_ book: Book) throws -> String {
        var hashes = SHA256()
        for index in 0..<book.count {
            try Task.checkCancellation()
            try autoreleasepool {
                let file = book.page(index)
                let size = try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                guard size > 0, size <= maxPage else { throw Issue("原有漫画页面无效") }
                let data = try Data(contentsOf:file,options:.mappedIfSafe)
                hashes.update(data:Data(ComicManifest.digest(data).utf8))
            }
        }
        return hashes.finalize().map { String(format:"%02x",$0) }.joined()
    }
    static func importFile(_ url: URL, title: String? = nil, allowDuplicate: Bool = false) throws -> Book {
        importLock.lock()
        defer { importLock.unlock() }
        try Task.checkCancellation()
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<Book, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { coordinated in
            result = Result {
                if try coordinated.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    return try importDirectory(coordinated, allowDuplicate:allowDuplicate)
                }
                let ext = coordinated.pathExtension.lowercased()
                if ext == "pdf" { return try importPDF(coordinated, title:title, allowDuplicate:allowDuplicate) }
                if !["zip","cbz"].contains(ext) {
                    let handle = try FileHandle(forReadingFrom:coordinated)
                    defer { try? handle.close() }
                    let prefix = try handle.read(upToCount:5) ?? Data()
                    if prefix == Data("%PDF-".utf8) { return try importPDF(coordinated,title:title,allowDuplicate:allowDuplicate) }
                    guard prefix.starts(with:[UInt8(0x50),0x4b,0x03,0x04]) else { throw Issue("不支持此文件格式，请选择 ZIP、CBZ、PDF 或图片文件夹") }
                }
                return try importArchive(coordinated, title: title, allowDuplicate:allowDuplicate)
            }
        }
        if let coordinationError { throw Issue("无法访问文件："+coordinationError.localizedDescription) }
        guard let result else { throw Issue("文件未就绪，请确认已下载到本机") }
        return try result.get()
    }
    private static func importArchive(_ url: URL, title: String?, allowDuplicate: Bool) throws -> Book {
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) }
        catch { throw Issue("无法打开 ZIP / CBZ："+error.localizedDescription) }
        var entries: [String: Entry] = [:]
        var metadata: Entry?
        var scanned = 0
        for entry in archive {
            scanned += 1
            guard scanned <= 10_000, entry.path.utf8.count <= 4096 else { throw Issue("压缩包目录项过多或文件名过长") }
            if entry.path == ComicManifest.filename {
                guard metadata == nil, entry.type == .file else { throw Issue("漫画元数据重复或无效") }
                metadata = entry
            } else if entry.type == .file && isImage(entry.path) {
                guard safePath(entry.path), entries[entry.path] == nil, entries.count < maxPages else {
                    throw Issue("压缩包目录、文件名或页数无效")
                }
                entries[entry.path] = entry
            }
        }
        func readEntry(_ entry: Entry, limit: Int) throws -> Data {
            guard UInt64(entry.uncompressedSize) <= UInt64(limit) else { throw Issue("压缩文件大小超限") }
            var data = Data()
            let crc = try archive.extract(entry) { chunk in
                guard chunk.count <= limit - data.count else { throw Issue("解压尺寸超限") }
                data.append(chunk)
            }
            guard crc == entry.checksum else { throw Issue("压缩包校验失败") }
            return data
        }
        let manifest = try metadata.map { try JSONDecoder().decode(ComicManifest.self, from: readEntry($0, limit: maxManifest)) }
        return try importPages(paths: Array(entries.keys), manifest: manifest,
                               fallbackTitle: title ?? url.deletingPathExtension().lastPathComponent, allowDuplicate:allowDuplicate) { path in
            guard let entry = entries[path] else { throw Issue("漫画缺页") }
            return try readEntry(entry, limit: maxPage)
        }
    }
    private static func importPDF(_ url:URL, title:String?, allowDuplicate:Bool) throws -> Book {
        guard let document = CGPDFDocument(url as CFURL), document.isUnlocked,
              (1...maxPages).contains(document.numberOfPages) else {
            throw Issue("PDF 无法读取、受密码保护或页数超限")
        }
        let paths = (1...document.numberOfPages).map { String(format:"%05d.jpg",$0) }
        return try importPages(paths:paths,manifest:nil,
                               fallbackTitle:title ?? url.deletingPathExtension().lastPathComponent,
                               allowDuplicate:allowDuplicate) { path in
            guard let index = Int(path.prefix(5)) else { throw Issue("PDF 缺页") }
            return try renderPDF(document, index)
        }
    }
    fileprivate static func renderPDF(_ document: CGPDFDocument, _ number: Int) throws -> Data {
        guard let page = document.page(at:number) else { throw Issue("PDF 缺页") }
        let box = page.getBoxRect(.mediaBox)
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { throw Issue("PDF 页面尺寸无效") }
        let rotated = abs(page.rotationAngle) % 180 != 0
        let width = rotated ? box.height : box.width
        let height = rotated ? box.width : box.height
        let scale = min(2,2400 / max(width,height))
        let size = CGSize(width:max(1,ceil(width*scale)),height:max(1,ceil(height*scale)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size:size,format:format).jpegData(withCompressionQuality:0.92) { renderer in
            let ctx = renderer.cgContext
            let rect = CGRect(origin:.zero,size:size)
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(rect)
            ctx.translateBy(x:0,y:size.height)
            ctx.scaleBy(x:1,y:-1)
            ctx.concatenate(page.getDrawingTransform(.mediaBox,rect:rect,rotate:0,preserveAspectRatio:true))
            ctx.drawPDFPage(page)
        }
    }
    private static func importDirectory(_ url: URL, allowDuplicate: Bool) throws -> Book {
        let fm = FileManager.default
        let base = url.standardizedFileURL.path
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var enumerationError: Error?
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: keys,
                                             options: [.skipsHiddenFiles], errorHandler: { _, error in
            enumerationError = error; return false
        }) else { throw Issue("无法读取所选目录") }
        var files: [String: URL] = [:]
        var metadata: URL?
        var scanned = 0
        for case let file as URL in enumerator {
            scanned += 1
            guard scanned <= 10_000 else { throw Issue("目录文件过多") }
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            if values.isDirectory == true {
                if file.lastPathComponent == "__MACOSX" { enumerator.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true, file.standardizedFileURL.path.hasPrefix(base + "/") else { continue }
            let path = String(file.standardizedFileURL.path.dropFirst(base.count + 1))
            if path == ComicManifest.filename { metadata = file }
            else if isImage(path) {
                guard safePath(path), files[path] == nil, files.count < maxPages else { throw Issue("目录文件名或页数无效") }
                files[path] = file
            }
        }
        if let enumerationError { throw enumerationError }
        func readBounded(_ file: URL, limit: Int) throws -> Data {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var data = Data()
            while let chunk = try handle.read(upToCount: min(65536, limit - data.count + 1)), !chunk.isEmpty {
                guard chunk.count <= limit - data.count else { throw Issue("文件大小超限") }
                data.append(chunk)
            }
            return data
        }
        let manifest = try metadata.map { try JSONDecoder().decode(ComicManifest.self, from: readBounded($0, limit: maxManifest)) }
        return try importPages(paths: Array(files.keys), manifest: manifest, fallbackTitle: url.lastPathComponent, allowDuplicate:allowDuplicate) { path in
            guard let file = files[path] else { throw Issue("漫画缺页") }
            return try readBounded(file, limit: maxPage)
        }
    }
}

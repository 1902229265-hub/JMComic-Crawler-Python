import SwiftUI
import ZIPFoundation
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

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
    func imageArchive(cbz: Bool) throws -> URL {
        guard count > 0, pendingCode == nil, missing?.isEmpty != false else {
            throw Issue("请先补齐缺页再导出漫画")
        }
        guard count <= Shelf.maxPages else { throw Issue("页数超过可导入上限（2000 页）") }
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
            try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
            try archive.addEntry(with: ComicManifest.filename, fileURL: manifestURL, compressionMethod: .none)
            return url
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
    func pdf() throws -> URL {
        guard count > 0, pendingCode == nil, missing?.isEmpty != false else { throw Issue("请先补齐缺页再导出 PDF") }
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
            guard !failed, CGPDFDocument(url as CFURL)?.numberOfPages == count else { throw Issue("有页面缺失或 PDF 无法读取，已停止导出") }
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
    private static let maxManifest = 1024 * 1024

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
                                    read: (String) throws -> Data) throws -> Book {
        let order = try ordered(paths, manifest: manifest)
        var b = try create(manifest?.title ?? fallbackTitle)
        var total = 0
        do {
            for (index, path) in order.enumerated() {
                try Task.checkCancellation()
                try autoreleasepool {
                    let data = try read(path)
                    guard data.count > 0, data.count <= maxPage, total <= maxTotal - data.count else {
                        throw Issue("第 \(index + 1) 页或解压总大小超限")
                    }
                    if let manifest, ComicManifest.digest(data) != manifest.pages[index].sha256 {
                        throw Issue("第 \(index + 1) 页完整性校验失败")
                    }
                    try b.validateAndStore(data, at: index)
                    total += data.count
                    b.count += 1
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
    static func importFile(_ url: URL, title: String? = nil) throws -> Book {
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<Book, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { coordinated in
            result = Result {
                if try coordinated.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    return try importDirectory(coordinated)
                }
                return try importArchive(coordinated, title: title)
            }
        }
        if let coordinationError { throw Issue("无法访问文件："+coordinationError.localizedDescription) }
        guard let result else { throw Issue("文件未就绪，请确认已下载到本机") }
        return try result.get()
    }
    private static func importArchive(_ url: URL, title: String?) throws -> Book {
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
                               fallbackTitle: title ?? url.deletingPathExtension().lastPathComponent) { path in
            guard let entry = entries[path] else { throw Issue("漫画缺页") }
            return try readEntry(entry, limit: maxPage)
        }
    }
    private static func importDirectory(_ url: URL) throws -> Book {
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
        return try importPages(paths: Array(files.keys), manifest: manifest, fallbackTitle: url.lastPathComponent) { path in
            guard let file = files[path] else { throw Issue("漫画缺页") }
            return try readBounded(file, limit: maxPage)
        }
    }
}

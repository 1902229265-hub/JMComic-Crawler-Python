import SwiftUI
import ZIPFoundation
import ImageIO
import UniformTypeIdentifiers

struct Issue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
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
    func validateAndStore(_ data: Data, at index: Int) throws {
        guard data.count <= 33554432,
              let source = CGImageSourceCreateWithData(data as CFData,nil),
              let fields = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w = fields[kCGImagePropertyPixelWidth] as? Int,
              let h = fields[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 32000000 / h,
              CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:64] as CFDictionary) != nil
        else { throw Issue("第 \(index+1) 页无法读取或尺寸过大") }
        try data.write(to:page(index),options:.atomic)
    }
    func imageArchive(cbz: Bool) throws -> URL {
        guard count > 0, pendingCode == nil, missing?.isEmpty != false else {
            throw Issue("请先补齐缺页再导出漫画")
        }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let reserved = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var name = title.components(separatedBy: reserved).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        while name.utf8.count > 180 { name.removeLast() }
        let url = directory.appendingPathComponent(name.isEmpty ? "PocketJM" : name)
            .appendingPathExtension(cbz ? "cbz" : "zip")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let archive = try Archive(url: url, accessMode: .create)
            for index in 0..<count {
                try autoreleasepool {
                    let source = page(index)
                    guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
                          let type = CGImageSourceGetType(image),
                          let ext = UTType(type as String)?.preferredFilenameExtension,
                          CGImageSourceGetStatus(image) == .statusComplete else {
                        throw Issue("第 \(index + 1) 页缺失或无法识别，已停止导出")
                    }
                    let entry = String(format: "%05d", index + 1) + "." + ext
                    try archive.addEntry(with: entry, fileURL: source, compressionMethod: .none)
                }
            }
            return url
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
    func pdf() throws -> URL {
        guard pendingCode == nil else { throw Issue("请先补齐缺页再导出 PDF") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PocketJM-\(id).pdf")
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
        if failed { try? FileManager.default.removeItem(at:url); throw Issue("有页面缺失，请重新导入") }
        return url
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
    static func importFile(_ url: URL) throws -> Book {
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        let archive = try Archive(url:url,accessMode:.read)
        let entries = archive.filter { entry in
            entry.type == .file && !entry.path.contains("__MACOSX") &&
            ["webp","jpg","jpeg","png","gif","bmp","heic"].contains((entry.path as NSString).pathExtension.lowercased())
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        guard (1...2000).contains(entries.count) else { throw Issue("请选择包含 1 至 2000 页图片的 ZIP 或 CBZ") }
        var b = try create(url.deletingPathExtension().lastPathComponent)
        do {
            var total = 0
            for entry in entries {
                try autoreleasepool {
                    guard entry.uncompressedSize <= 33554432 else { throw Issue("单页超过 32 MB") }
                    var data = Data()
                    let crc = try archive.extract(entry) { chunk in
                        total += chunk.count
                        guard data.count+chunk.count <= 33554432, total <= 1073741824 else { throw Issue("解压尺寸超限") }
                        data.append(chunk)
                    }
                    guard crc == entry.checksum else { throw Issue("压缩包校验失败") }
                    try b.validateAndStore(data,at:b.count)
                    b.count += 1
                }
            }
            try commit(b)
            return b
        } catch { try? FileManager.default.removeItem(at:b.folder); throw error }
    }
}

import UIKit
import CryptoKit

actor Ahead {
    static let shared=Ahead()
    private let folder=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("Pages150")
    private func file(_ key:String)->URL {
        folder.appendingPathComponent(SHA256.hash(data:Data(key.utf8)).map{String(format:"%02x",$0)}.joined())
    }
    func cached(_ key:String)->UIImage? { UIImage(contentsOfFile:file(key).path) }
    func save(_ image:UIImage,_ key:String) {
        let fm=FileManager.default
        try? fm.createDirectory(at:folder,withIntermediateDirectories:true)
        guard let data=image.jpegData(compressionQuality:0.95) else {return}
        try? data.write(to:file(key),options:.atomic)
        let keys:Set<URLResourceKey>=[.fileSizeKey,.contentModificationDateKey]
        guard let files=try? fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:Array(keys)) else {return}
        let list=files.map { ($0,try? $0.resourceValues(forKeys:keys)) }
        var bytes=0
        for entry in list.sorted(by:{($0.1?.contentModificationDate ?? .distantPast) > ($1.1?.contentModificationDate ?? .distantPast)}) {
            bytes+=entry.1?.fileSize ?? 0
            if bytes>240000000 {try? fm.removeItem(at:entry.0)}
        }
    }
    static func window(_ heat:ProcessInfo.ThermalState,low:Bool)->Int {
        if heat == .critical {return 0}
        if low {return 1}
        return heat == .serious ? 2:5
    }
    static func limit()->Int {
        let p=ProcessInfo.processInfo
        return window(p.thermalState,low:p.isLowPowerModeEnabled)
    }
    func prepare(_ book:Book,after index:Int,scale:Int,paint:Bool,fast:Bool) async {
        for offset in 1...5 {
            let i=index+offset
            guard !Task.isCancelled,offset<=Self.limit(),i<book.count else {return}
            let key="\(book.id)-\(i)-\(scale)-\(paint)-\(fast)"
            if book.missing?.contains(i)==true || FileManager.default.fileExists(atPath:file(key).path) {continue}
            guard let img=PageAI.thumbnail(book.page(i),limit:2950) else {continue}
            do {
                let result=try await Painter.shared.apply(img,scale:scale,color:paint,fast:fast,cover:book.page(0))
                try Task.checkCancellation()
                save(result,key)
            } catch {return}
        }
    }
}

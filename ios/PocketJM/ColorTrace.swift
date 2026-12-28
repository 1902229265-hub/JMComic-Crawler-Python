import SwiftUI
import UIKit
import ImageIO
import UniformTypeIdentifiers
import ZIPFoundation

// A trace lives for one explicit, local export. No shelf or cache writes.
final class ColorTrace {
    let folder:URL
    var report:[String]=[]
    init(_ folder:URL) {self.folder=folder}
    func data(_ bytes:Data,_ name:String) throws {
        try bytes.write(to:folder.appendingPathComponent(name),options:.atomic)
    }
    func png(_ image:UIImage,_ name:String) throws {
        guard let bytes=image.pngData() else {throw Issue("PNG 编码失败")}
        try data(bytes,name+".png")
    }
    func gray(_ samples:[UInt8],_ w:Int,_ h:Int,_ name:String) throws {
        guard let provider=CGDataProvider(data:Data(samples) as CFData),
              let cg=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:[],provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent) else {throw Issue("无法生成诊断图")}
        try png(UIImage(cgImage:cg),name)
    }
    func features(_ tensors:[Data],fast:Bool,noSAM:Bool,w:Int,h:Int) throws {
        report.append("generator=\(w)x\(h) · SAM="+((fast || noSAM) ? "关闭，特征全零" : "1024x1024"))
        report.append("04 是 256 通道均方根强度图，每层独立归一化，无分割蒙版或阈值。bin 为小端 Float32，CHW。03 原始值范围约 [-1,1]。")
        for (i,tensor) in tensors.enumerated() {
            let cols=(fast ? w/16 : 64)>>i, rows=(fast ? h/16 : 64)>>i
            let n=cols*rows
            guard tensor.count==256*n*4 else {throw Issue("SAM 特征尺寸不符")}
            let label="04-sam\(i)-\(cols)x\(rows)"
            try data(tensor,label+"-CHW-f32le.bin")
            var energy=[Float](repeating:0,count:n)
            tensor.withUnsafeBytes { raw in
                let x=raw.bindMemory(to:Float.self)
                for j in x.indices {energy[j%n]+=x[j]*x[j]}
            }
            let rms=energy.map{sqrt($0/256)}
            guard rms.allSatisfy({$0.isFinite}) else {throw Issue("SAM 特征异常")}
            let peak=max(rms.max() ?? 0,0.000001)
            try gray(rms.map{UInt8(min(255,$0/peak*255))},cols,rows,label+"-RMS")
        }
    }
    private func samples(_ image:UIImage,_ w:Int,_ h:Int,light:Bool=false) throws -> [UInt8] {
        guard let cg=image.cgImage,let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue),
              let data=ctx.data else {throw Issue("像素读取失败")}
        ctx.draw(cg,in:CGRect(x:0,y:0,width:w,height:h))
        let p=data.assumingMemoryBound(to:UInt8.self)
        defer {withExtendedLifetime(ctx){}}
        var v=[UInt8](repeating:0,count:w*h)
        for i in v.indices {
            let r=p[4*i],g=p[4*i+1],b=p[4*i+2]
            if light {
                let red:Int=Int(r)*30
                let green:Int=Int(g)*59
                let blue:Int=Int(b)*11
                let weighted:Int=red+green+blue
                v[i]=UInt8(weighted/100)
            }
            else {v[i]=max(r,g,b)-min(r,g,b)}
        }
        return v
    }
    func compare(_ source:UIImage,_ raw:UIImage,_ old:UIImage,_ final:UIImage) throws {
        let w=Int(source.size.width),h=Int(source.size.height)
        let g=try samples(source,w,h,light:true)
        let r=try samples(raw,w,h),a=try samples(old,w,h),b=try samples(final,w,h)
        var loss=[UInt8](repeating:0,count:r.count)
        var total=0,legacy=0,remaining=0,bright=0
        for i in r.indices where r[i]>=12 {
            total+=1
            if a[i]<12 {
                legacy+=1
                if g[i]>=240 {bright+=1}
                loss[i]=128
            }
            if b[i]<12 {remaining+=1;loss[i]=255}
        }
        report.append("分析尺寸 \(w)x\(h)，RGB 最大与最小通道差 ≥ 12 作为统计判据，不参与模型分割。")
        report.append("总像素 \(r.count)，原始输出放大后有色 \(total)，旧合成失色 \(legacy)，其中亮度≥240 的 \(bright)，新合成失色 \(remaining)。")
        report.append("07 白色=新合成后仍低于阈值，灰色=旧合成失色但已恢复，黑色=其他。最终图在超分、整页低彩度回退及 JPEG 缓存前导出。")
        try gray(loss,w,h,"07-loss")
    }
    static func export(ai:PageAI,url:URL,page:Int,fast:Bool,coreML:Bool,noSAM:Bool) throws -> URL {
        let fm=FileManager.default
        let folder=fm.temporaryDirectory.appendingPathComponent("Color-p\(page)-"+UUID().uuidString)
        let archive=folder.appendingPathExtension("zip")
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:folder)}
        guard let source=PageAI.thumbnail(url,limit:2950) else {throw Issue("请先补下载本页")}
        let trace=ColorTrace(folder)
        var ext="bin"
        if let src=CGImageSourceCreateWithURL(url as CFURL,nil),let type=CGImageSourceGetType(src) {
            ext=UTType(type as String)?.preferredFilenameExtension ?? ext
        }
        try fm.copyItem(at:url,to:folder.appendingPathComponent("00-original."+ext))
        try trace.png(source,"01-reader")
        trace.report=["Pocket JM 1.7.2 · page \(page) · noSAM=\(noSAM) · fast=\(fast) · Core ML EP requested=\(coreML)"]
        PJResetTimer()
        _=try ai.paint(source,cover:nil,fast:fast,coreML:coreML,noSAM:noSAM,trace:trace)
        trace.report.append("ORT Run 总耗时 \(Int(PJPredictionSeconds()*1000)) ms，绕过缓存，不含编码和保存。")
        try trace.data(Data(trace.report.joined(separator:"\n").utf8),"report.txt")
        do {try fm.zipItem(at:folder,to:archive,shouldKeepParent:false)}
        catch {try? fm.removeItem(at:archive);throw error}
        return archive
    }
}

struct ColorExportView:View {
    let url:URL
    let page:Int
    let fast:Bool
    let coreML:Bool
    let noSAM:Bool
    @State private var zip:URL?
    @State private var busy=false
    @State private var error=""
    @State private var task:Task<Void,Never>?
    var body:some View {
        Section("上色诊断 · 第 \(page) 页") {
            Button(busy ? "正在重新推理…" : "生成本页诊断包") {
                busy=true
                error=""
                if let zip {try? FileManager.default.removeItem(at:zip)}
                zip=nil
                task=Task {
                    defer {busy=false}
                    do {
                        let file=try await Painter.shared.diagnose(url,page:page,fast:fast,coreML:coreML,noSAM:noSAM)
                        if Task.isCancelled {try? FileManager.default.removeItem(at:file)}
                        else {zip=file}
                    } catch {self.error=error.localizedDescription}
                }
            }.disabled(busy)
            if busy {ProgressView()}
            if let zip {ShareLink(item:zip) {Label("保存或分享 ZIP",systemImage:"square.and.arrow.up")}}
            if !error.isEmpty {Text(error).foregroundStyle(.red)}
            Text("仅在本机重新上色。含原图、模型输出、SAM 特征和合成对照，快速及精细无 SAM 模式的 SAM 特征全零。请先保存再关闭。").font(.caption)
        }.onDisappear {
            task?.cancel()
            if let zip {try? FileManager.default.removeItem(at:zip)}
        }
    }
}

#if targetEnvironment(simulator)
extension ColorTrace {
    static func smoke(_ url:URL) async throws {
        for fast in [false,true] {
            let zip=try await Painter.shared.diagnose(url,page:1,fast:fast,coreML:false)
            defer {try? FileManager.default.removeItem(at:zip)}
            let files=try Archive(url:zip,accessMode:.read)
            for prefix in ["00-original.","01-reader.png","02-input.png","03-raw.png","03-rgb","04-sam0","04-sam1","05-legacy.png","06-final.png","07-loss.png","report.txt"] {
                guard files.contains(where:{$0.path.hasPrefix(prefix) && $0.uncompressedSize>0}) else {throw Issue("ZIP missing "+prefix)}
            }
        }
        let f=UIGraphicsImageRendererFormat()
        f.scale=1
        let size=CGSize(width:96,height:96)
        let renderer=UIGraphicsImageRenderer(size:size,format:f)
        func solid(_ color:UIColor)->UIImage {
            renderer.image { ctx in color.setFill(); ctx.fill(CGRect(origin:.zero,size:size)) }
        }
        let ai=PageAI(),white=solid(.white)
        let tint=solid(UIColor(red:0.78,green:0.68,blue:0.63,alpha:1))
        let before=try ai.composite(white,shade:tint,protect:false)
        let after=try ai.composite(white,shade:tint,protect:true)
        let a=Painter.colorCoverage(before),b=Painter.colorCoverage(after)
        print("COLOR highlight old=\(a) new=\(b)")
        guard b>a else {throw Issue("highlight recovery failed")}
        let neutral=try ai.composite(white,shade:white,protect:true)
        guard Painter.colorCoverage(neutral)==0 else {throw Issue("tinted neutral")}
    }
}
#endif

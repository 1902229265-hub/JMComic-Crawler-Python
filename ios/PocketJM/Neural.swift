import UIKit
import CryptoKit
enum Weights: String, CaseIterable {
    case scale, paint, lite
    var url: URL {
        if self == .lite { return URL(string:"https://huggingface.co/skillsafe-ai/realesr-animevideov3/resolve/main/model.onnx")! }
        return URL(string:"https://huggingface.co/" + (self == .scale ?
            "deepghs/imgutils-models/resolve/main/real_esrgan/RealESRGAN_x4plus_anime_6B.onnx" :
            "Faridzar/manga-colorization-v2-onnx/resolve/main/manga-colorize-f16s.onnx"))!
    }
    var digest: String {
        if self == .lite { return "78baa685a1a92cac6e14ab2af2a8ad0ef56fa48629563b1414e3a7acc54d86e2" }
        return self == .scale ? "2648cab4c4343541c1aa291c6754e9e8edbe7a813fffc2a677423dd12cb6b7f7" :
        "c7383a3ae181d863e0df7ac8a53bbdb2b889e1df44c5a91ced14ba5f3ced483d"
    }
    var title: String { self == .scale ? "精细超分 · 17.9 MB" : "上色 · 61.7 MB" }
    var resource:URL { Bundle.main.bundleURL.appendingPathComponent(rawValue+".onnx") }
    var bundled:Bool { self == .lite || FileManager.default.fileExists(atPath:resource.path) }
    var file: URL {
        if self == .lite { return Bundle.main.bundleURL.appendingPathComponent("PocketLite.onnx") }
        if bundled {return resource}
        let localName = self == .paint ? "paint-f16s" : rawValue
        return FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("Models").appendingPathComponent(localName+".onnx")
    }
    var ready: Bool { FileManager.default.fileExists(atPath:file.path) }
    func install(_ src: URL) throws {
        guard !bundled else { throw Issue("内置模型无需安装") }
        let size = try src.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= (self == .scale ? 100000000 : 150000000) else { throw Issue("文件大小异常") }
        let data = try Data(contentsOf:src,options:.mappedIfSafe)
        let sha = SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
        guard sha == digest else { throw Issue("校验失败，请使用指定版本的 ONNX 文件") }
        try saveVerified(data)
    }
    func saveVerified(_ data:Data) throws {
        guard !bundled else { return }
        try Task.checkCancellation()
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try data.write(to:file,options:.atomic)
    }
}

private final class Network {
    let model: PJModel
    init(_ weights:Weights) throws {
        model = try PJModel(path:weights.file.path)
    }
    func process(_ img:UIImage, w:Int, h:Int, paint:Bool, exposure:Float = 1) throws -> UIImage {
        guard let cg = img.cgImage else { throw Issue("图片无法读取") }
        let n = w*h, c = paint ? 5 : 3
        let space = CGColorSpaceCreateDeviceRGB()
        let format = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:space,bitmapInfo:format),
              let raw = ctx.data, let buffer = NSMutableData(length:n*c*4) else { throw Issue("可用内存不足") }
        ctx.draw(cg,in:CGRect(x:0,y:0,width:w,height:h))
        let px = raw.assumingMemoryBound(to:UInt8.self)
        let floats = buffer.mutableBytes.assumingMemoryBound(to:Float.self)
        if paint { memset(buffer.mutableBytes,0,buffer.length) }
        for i in 0..<n {
            let j = i*4
            let r = Float(px[j])/255, g = Float(px[j+1])/255, b = Float(px[j+2])/255
            if paint { floats[i] = exposure * (0.299*r + 0.587*g + 0.114*b) }
            else { floats[i] = r; floats[n+i] = g; floats[2*n+i] = b }
        }
        let data = try model.infer(buffer,width:w,height:h,channels:c) as NSData
        defer { withExtendedLifetime(data) {} }
        let factor = paint ? 1 : 4
        let m = n*factor*factor
        guard data.length == m*12, let dst = CGContext(data:nil,width:w*factor,height:h*factor,bitsPerComponent:8,bytesPerRow:w*factor*4,space:space,bitmapInfo:format), let ptr = dst.data else { throw Issue("模型输出尺寸异常") }
        let v = data.bytes.assumingMemoryBound(to:Float.self)
        let rgb = ptr.assumingMemoryBound(to:UInt8.self)
        for i in 0..<m {
            let gray:Float = paint ? (v[i]*0.299 + v[m+i]*0.587 + v[2*m+i]*0.114) : 0
            for k in 0..<3 {
                let channel = v[k*m+i]
                let x = paint ? gray + 1.32*(channel-gray) : channel
                guard x.isFinite else { throw Issue("模型输出数值异常") }
                rgb[i*4+k] = UInt8(min(255,max(0,x*255+0.5)))
            }
        }
        guard let image = dst.makeImage() else { throw Issue("生成图片失败") }
        return UIImage(cgImage:image)
    }
}

actor Painter {
    static let shared = Painter()
    private var nets = [Weights:Network]()
    func remove(_ w:Weights) throws {
        guard !w.bundled else { nets[w] = nil; return }
        nets[w] = nil
        try FileManager.default.removeItem(at:w.file)
    }
    private func net(_ w:Weights) throws -> Network {
        guard w.ready else { throw Issue("请在阅读设置下载模型") }
        if let cached = nets[w] { return cached }
        let model = try Network(w)
        nets[w] = model
        return model
    }
    private func draw(_ size:CGSize,_ body:()->Void) -> UIImage {
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1; f.opaque = true; f.preferredRange = .standard
        return UIGraphicsImageRenderer(size:size,format:f).image { _ in body() }
    }
    private func merge(_ paper:UIImage,_ prediction:UIImage) throws -> UIImage {
        guard let ink = paper.cgImage, let rgb = prediction.cgImage else { throw Issue("上色图片读取失败") }
        let w = ink.width, h = ink.height
        let mode = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:space,bitmapInfo:mode),
              let mask = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue),
              let raw = ctx.data, let mono = mask.data else { throw Issue("上色内存不足") }
        let rect = CGRect(x:0,y:0,width:w,height:h)
        ctx.interpolationQuality = .high
        ctx.draw(rgb,in:rect)
        mask.draw(ink,in:rect)
        let dst = raw.assumingMemoryBound(to:UInt8.self)
        let line = mono.assumingMemoryBound(to:UInt8.self)
        for i in 0..<(w*h) {
            let gray = Int(line[i])
            if gray >= 232 { continue }
            let gain = 24 + gray
            let k = 4*i
            dst[k] = UInt8(Int(dst[k])*gain/255)
            dst[k+1] = UInt8(Int(dst[k+1])*gain/255)
            dst[k+2] = UInt8(Int(dst[k+2])*gain/255)
        }
        guard let out = ctx.makeImage() else {throw Issue("上色合成失败")}
        return UIImage(cgImage:out)
    }
    nonisolated static func colorCoverage(_ image:UIImage) -> Double {
        let mode = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let img = image.cgImage, let ctx = CGContext(data:nil,width:96,height:96,bitsPerComponent:8,bytesPerRow:384,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:mode), let data = ctx.data else { return 0 }
        ctx.draw(img,in:CGRect(x:0,y:0,width:96,height:96))
        let p = data.assumingMemoryBound(to:UInt8.self)
        var count = 0
        for i in 0..<(96*96) {
            let r = Int(p[i*4]), g = Int(p[i*4+1]), b = Int(p[i*4+2])
            if max(r,g,b) - min(r,g,b) >= 12 { count += 1 }
        }
        return Double(count)/9216
    }
    func apply(_ source:UIImage, scale:Int, color:Bool, fast:Bool = true, report:@Sendable (String,Double)->Void = {_,_ in}) throws -> UIImage {
        try Task.checkCancellation()
        let size = source.size
        let side = max(size.width,size.height)
        var image = source
        if color {
            report("加载上色模型",0.02)
            let colorModel = try net(.paint)
            try Task.checkCancellation()
            report("分析画面颜色",0.10)
            let ratio = min(1,(fast ? 352 : 640)/side)
            let w = max(128,Int(size.width*ratio/32+0.5)*32)
            let h = max(128,Int(size.height*ratio/32+0.5)*32)
            var shade = try colorModel.process(source,w:w,h:h,paint:true)
            try Task.checkCancellation()
            if Self.colorCoverage(shade) < 0.01 {
                report("重新分析画面明暗",0.25)
                shade = try colorModel.process(source,w:w,h:h,paint:true,exposure:0.86)
            }
            image = try merge(source,shade)
            if Self.colorCoverage(image) < 0.001 {
                #if targetEnvironment(simulator)
                throw Issue("No color: input=\(Self.colorCoverage(source)) model=\(Self.colorCoverage(shade)) output=\(Self.colorCoverage(image))")
                #else
                throw Issue("这页没有预测出明显颜色，已保留原图。可切换精细模式重试。")
                #endif
            }
        }
        guard scale > 1 else { return image }
        let start:Double = color ? 0.40 : 0.02
        report(fast ? "加载轻量超分" : "加载精细超分",start)
        let model = try net(fast ? .lite : .scale)
        try Task.checkCancellation()
        let ratio = min(1,4096/(CGFloat(scale)*side))
        let target = CGSize(width:max(1,Int(size.width*ratio))*scale,height:max(1,Int(size.height*ratio))*scale)
        // The compact network always emits 4x. Avoid calculating pixels that 2x discards.
        let divisor = fast ? 4 : scale
        let w = max(1,Int(ceil(target.width/CGFloat(divisor))))
        let h = max(1,Int(ceil(target.height/CGFloat(divisor))))
        let total = ((w+159)/160)*((h+159)/160)
        var done = 0
        report("超分 0 / \(total)",start)
        let base = draw(CGSize(width:w,height:h)) { image.draw(in:CGRect(x:0,y:0,width:w,height:h)) }
        guard let cg = base.cgImage else { throw Issue("图片解码失败") }
        var failure:Error?
        let result = draw(target) {
            for y in stride(from:0,to:h,by:160) {
                for x in stride(from:0,to:w,by:160) {
                    do {
                        try Task.checkCancellation()
                        try autoreleasepool {
                            let rect = CGRect(x:x,y:y,width:min(160,w-x),height:min(160,h-y))
                            let box = rect.insetBy(dx:-12,dy:-12).intersection(CGRect(x:0,y:0,width:w,height:h))
                            guard let tile = cg.cropping(to:box) else { throw Issue("分块失败") }
                            let out = try model.process(UIImage(cgImage:tile),w:Int(box.width),h:Int(box.height),paint:false)
                            let transform = CGAffineTransform(scaleX:CGFloat(divisor),y:CGFloat(divisor))
                            let context = UIGraphicsGetCurrentContext()
                            context?.saveGState()
                            context?.clip(to:rect.applying(transform))
                            out.draw(in:box.applying(transform))
                            context?.restoreGState()
                            done += 1
                            report("超分 \(done) / \(total)",start+(1-start)*Double(done)/Double(total))
                        }
                    } catch { failure = error; return }
                }
            }
        }
        try Task.checkCancellation()
        if let error = failure { throw error }
        return result
    }
}

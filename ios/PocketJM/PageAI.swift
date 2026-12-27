import UIKit
import ImageIO

final class PageAI {
    private var art:PJModel?
    private var color:PJModel?
    private var sam:PJModel?
    private var accelerated=false
    private func model(_ name:String) throws -> PJModel {
        try PJModel(path:Bundle.main.bundleURL.appendingPathComponent(name+".onnx").path,accelerate:accelerated && name != "art")
    }
    private func pixels(_ image:UIImage,_ w:Int,_ h:Int) throws -> [UInt8] {
        var rgba=[UInt8](repeating:255,count:w*h*4)
        try rgba.withUnsafeMutableBytes { p in
            guard let cg=image.cgImage,let context=CGContext(data:p.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Issue("图像读取失败") }
            context.interpolationQuality = .high
            context.draw(cg,in:CGRect(x:0,y:0,width:w,height:h))
        }
        return rgba
    }
    private func bitmap(_ data:[UInt8],_ width:Int,_ height:Int,_ gray:Bool=false) throws -> UIImage {
        let c=gray ? 1:4
        guard let provider=CGDataProvider(data:Data(data) as CFData),
              let cg=CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:c*8,bytesPerRow:c*width,space:gray ? CGColorSpaceCreateDeviceGray():CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:gray ? 0:CGImageAlphaInfo.noneSkipLast.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent) else {throw Issue("图像输出失败")}
        return UIImage(cgImage:cg)
    }
    private func bytes(_ a:[Float])->Data { a.withUnsafeBytes { Data($0) } }
    private func luma(_ a:[UInt8],_ i:Int)->Float {
        (Float(a[i])*0.299 + Float(a[i+1])*0.587 + Float(a[i+2])*0.114)/255
    }
    private func byte(_ x:Float)->UInt8 { UInt8(max(0,min(255,x*255+0.5))) }
    func paint(_ source:UIImage,cover:URL?,fast:Bool,coreML:Bool) throws -> UIImage {
        if accelerated != coreML {
            color=nil
            sam=nil
            accelerated=coreML
        }
        try Task.checkCancellation()
        if fast { sam=nil }
        if color == nil {color=try model("paint")}
        let ratio=CGFloat(384)/max(source.size.width,source.size.height)
        let w=fast ? max(128,Int(source.size.width*ratio/32+0.5)*32) : 512
        let h=fast ? max(128,Int(source.size.height*ratio/32+0.5)*32) : 512
        let n=w*h
        var p=try pixels(source,w,h)
        var a=[Float](repeating:0,count:n)
        for i in 0..<n {a[i]=2*luma(p,i*4)-1}
        var features:[Data]
        if fast {
            features=[Data(count:256*(h/16)*(w/16)*4),Data(count:256*(h/32)*(w/32)*4)]
        } else {
            if sam == nil {sam=try model("sam")}
            let input=try pixels(source,1024,1024)
            let plane=1024*1024
            var rgb=[Float](repeating:0,count:3*plane)
            for i in 0..<plane {
                let value=luma(input,4*i)
                rgb[i]=value; rgb[i+plane]=value; rgb[i+2*plane]=value
            }
            guard let maps=try sam?.predict([bytes(rgb)],width:1024,height:1024),maps.count==2 else {throw Issue("精细识别失败，请切换快速模式")}
            features=maps
        }
        try Task.checkCancellation()
        let inputs=[bytes(a)]+features+[Data(count:4096)]
        guard let result=try color?.predict(inputs,width:w,height:h).first,result.count==n*12 else {throw Issue("上色输出异常")}
        try result.withUnsafeBytes { raw in
            let values=raw.bindMemory(to:Float.self)
            for i in 0..<n {
                for k in 0..<3 {
                    let x=values[k*n+i]
                    guard x.isFinite else {throw Issue("颜色数值异常")}
                    p[i*4+k]=byte((x+1)*0.5)
                }
            }
        }
        try Task.checkCancellation()
        let shade=try bitmap(p,w,h)
        let format=UIGraphicsImageRendererFormat()
        format.scale=1;format.opaque=true;format.preferredRange = .standard
        let rect=CGRect(origin:.zero,size:source.size)
        return UIGraphicsImageRenderer(size:source.size,format:format).image { _ in
            shade.draw(in:rect)
            source.draw(in:rect,blendMode:.luminosity,alpha:0.78)
        }
    }
    static func thumbnail(_ url:URL,limit:Int)->UIImage? {
        let opts=[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:limit] as CFDictionary
        guard let s=CGImageSourceCreateWithURL(url as CFURL,nil),let img=CGImageSourceCreateThumbnailAtIndex(s,0,opts) else {return nil}
        return UIImage(cgImage:img)
    }
    func double(_ source:UIImage,report:(String,Double)->Void) throws -> UIImage {
        let ratio=min(1,2048/max(source.size.width,source.size.height))
        let w=max(1,Int(source.size.width*ratio)),h=max(1,Int(source.size.height*ratio))
        let p=try pixels(source,w,h)
        var out=[UInt8](repeating:0,count:w*h*4)
        if art == nil { art=try model("art") }
        let total=((w+239)/240)*((h+239)/240)
        var done=0
        for y in stride(from:0,to:h,by:240) {
            for x in stride(from:0,to:w,by:240) {
                try Task.checkCancellation()
                try autoreleasepool {
                    var tile=[Float](repeating:0,count:65536)
                    for j in 0..<256 {
                        let row=min(h-1,max(0,y+j-8))*w
                        for i in 0..<256 {tile[j*256+i]=luma(p,4*(row+min(w-1,max(0,x+i-8))))}
                    }
                    let input=NSMutableData(data:bytes(tile))
                    func infer() throws -> Data {
                        guard let v=try art?.infer(input,width:256,height:256,channels:1),v.count==512*512*4 else {throw Issue("超分输出异常")}
                        return v
                    }
                    let result:Data
                    do { result=try infer() } catch {
                        UserDefaults.standard.set(true,forKey:"artCPU")
                        art=try model("art")
                        result=try infer()
                    }
                    try result.withUnsafeBytes { raw in
                        let a=raw.bindMemory(to:Float.self)
                        for j in 0..<min(480,(h-y)*2) {
                            let row=(2*y+j)*w*2+2*x
                            for i in 0..<min(480,(w-x)*2) {
                                let v=a[(j+16)*512+i+16]
                                guard v.isFinite else { throw Issue("超分数值异常") }
                                out[row+i]=byte(v)
                            }
                        }
                    }
                }
                done+=1
                report("极速 2× · \(done)/\(total)",Double(done)/Double(total))
            }
        }
        let light=try bitmap(out,w*2,h*2,true)
        let format=UIGraphicsImageRendererFormat()
        format.scale=1;format.opaque=true;format.preferredRange = .standard
        let rect=CGRect(x:0,y:0,width:2*w,height:2*h)
        return UIGraphicsImageRenderer(size:rect.size,format:format).image { _ in
            source.draw(in:rect)
            light.draw(in:rect,blendMode:.luminosity,alpha:1)
        }
    }
}

import SwiftUI
import UIKit

// One instance per attempt. Ownership moves serially from Ahead to
// Painter and back; the UI only receives frozen strings.
final class PageTiming {
    static var now:Double { ProcessInfo.processInfo.systemUptime }
    static func ms(_ seconds:Double?)->String {
        guard let seconds else {return "-"}
        return String(format:"%.2f",max(0,seconds)*1000)
    }
    let id=String(UUID().uuidString.prefix(8))
    var queue:Double=0
    var cache:Double=0
    var tier="miss"
    var decode:Double?
    var sam:Double?
    var generator:Double?
    var composite:Double?
    var save:Double?
    var disk="skipped"
    var fallback:Int?
    var ort:Double?
    var log:String {
        let ms=Self.ms
        return "attempt=\(id) cacheHit=\(tier != "miss") tier=\(tier) cacheMs=\(ms(cache)) queueMs=\(ms(queue)) decodeMs=\(ms(decode)) samMs=\(ms(sam)) generatorMs=\(ms(generator)) compositeMs=\(ms(composite)) saveMs=\(ms(save)) disk=\(disk) ortMs=\(ms(ort)) fallbackCode=\(fallback.map{String($0)} ?? "-")"
    }
    var details:String {
        let ms=Self.ms
        let label=tier == "miss" ? "未命中" : (tier == "memory" ? "内存命中" : "磁盘命中")
        var rows=["\(label) \(ms(cache)) · 排队 \(ms(queue))"]
        if let fallback {rows.append("Core ML → CPU（\(fallback)）")}
        if tier=="miss" {
            rows.append("原图 \(ms(decode)) · 推理 \(ms(ort))")
            if generator != nil {rows.append("SAM \(ms(sam)) · 生成 \(ms(generator))")}
            rows.append("合成 \(ms(composite)) · 保存 \(ms(save))"+(disk=="failed" ? " 失败" : ""))
        }
        return rows.joined(separator:"\n")
    }
}

// Observe a refresh timestamp after the matching image entered the view.
// This is a presentation estimate, not a hardware scan-out measurement.
struct PageFrameProbe:UIViewRepresentable {
    let onFrame:@MainActor (Double)->Void
    final class Probe:UIView {
        var onFrame:(@MainActor (Double)->Void)?
        var link:CADisplayLink?
        var attached=0.0
        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard window != nil else {return}
            attached=PageTiming.now
            let clock=CADisplayLink(target:self,selector:#selector(tick(_:)))
            link=clock
            clock.add(to:.main,forMode:.common)
        }
        func stop() {link?.invalidate();link=nil}
        @objc private func tick(_ clock:CADisplayLink) {
            guard let window,clock.timestamp>=attached,
                  convert(bounds,to:window).intersects(window.bounds) else {return}
            stop()
            onFrame?(clock.timestamp)
        }
    }
    func makeUIView(context:Context)->Probe {
        let view=Probe(frame:.zero)
        view.isUserInteractionEnabled=false
        view.onFrame=onFrame
        return view
    }
    func updateUIView(_ view:Probe,context:Context) {}
    static func dismantleUIView(_ view:Probe,coordinator:()) {view.stop()}
}

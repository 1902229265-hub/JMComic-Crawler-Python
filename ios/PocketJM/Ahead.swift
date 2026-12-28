import UIKit
import CryptoKit

struct LowChroma: LocalizedError {
    var errorDescription:String? { "本页彩度过低，保留原图，本次阅读跳过" }
}

struct PageJob:Hashable {
    let id:UUID
    let index:Int
    let scale:Int
    let paint:Bool
    let fast:Bool
    var coreML=false
    var noSAM=false
    var provider:String { paint ? (coreML ? "CoreML-EP" : "CPU") : "SR" }
    var key:String { "\(id)-\(index)-\(scale)-\(paint)-\(fast)-2950-light160-sam512-sr160-\(provider)\(paint ? "-blend171" : "")\(noSAM ? "-noSAM512" : "")" }
    var label:String { "p=\(index+1) key=\(SHA256.hash(data:Data(key.utf8)).prefix(6).map{String(format:"%02x",$0)}.joined()) fast=\(fast) paint=\(paint) scale=\(scale) noSAM=\(noSAM) colorProvider=\(provider)" }
    func at(_ i:Int)->Self { Self(id:id,index:i,scale:scale,paint:paint,fast:fast,coreML:coreML,noSAM:noSAM) }
}

enum PageEvent {
    case ready(UIImage,String,String)
    case failed(String)
    case progress(String,Double)
    case ahead(String)
}

actor Ahead {
    typealias Send = @MainActor @Sendable (PageEvent)->Void
    private let memory = NSCache<NSString,UIImage>()
    private var lines=[String]()
    private var metrics=[PageJob:PageTiming]()
    func displayLog(_ line:String) {record(line)}
    private var pending=[PageJob]()
    private var running:PageJob?
    private var current:PageJob?
    private var queued=[PageJob:Double]()
    private var low=Set<Int>()
    // Keep the requested key for UI identity, but store and look up the actual backend.
    private var cpuFallback:Int?
    private func effective(_ job:PageJob)->PageJob {
        var actual=job
        if cpuFallback != nil {actual.coreML=false}
        return actual
    }
    private var memoryOnly=Set<PageJob>()
    private var completed=Set<PageJob>()
    private var failed=Set<PageJob>()
    private var generation=0
    private var notify:Send?
    private var count=0
    private var cap=0
    private var pumping=false
    private var now:Double { ProcessInfo.processInfo.systemUptime }
    private func ms(_ start:Double)->Int { Int((now-start)*1000) }
    init() {
        memory.countLimit=3
        memory.totalCostLimit=84000000
    }
    func log()->String { lines.joined(separator:"\n") }
    private func record(_ line:String) {
        lines.append(String(format:"%.3f ",now)+line)
        if lines.count>1600 { lines.removeFirst(200) }
    }
    private func send(_ event:PageEvent) {
        if let notify { Task { @MainActor in notify(event) } }
    }
    private let folder=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("Pages170")
    private func file(_ key:String)->URL {
        folder.appendingPathComponent(SHA256.hash(data:Data(key.utf8)).map{String(format:"%02x",$0)}.joined())
    }
    func cached(_ key:String)->UIImage? { UIImage(contentsOfFile:file(key).path) }
    func save(_ image:UIImage,_ key:String) throws {
        #if targetEnvironment(simulator)
        if rejectKey==key {throw Issue("injected write failure")}
        #endif
        let fm=FileManager.default
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        guard let data=image.jpegData(compressionQuality:0.95) else {throw Issue("缓存写入失败")}
        try data.write(to:file(key),options:.atomic)
        let keys:Set<URLResourceKey>=[.fileSizeKey,.contentModificationDateKey]
        guard let files=try? fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:Array(keys)) else {throw Issue("缓存写入失败")}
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
    #if targetEnvironment(simulator)
    private var rejectKey:String?
    private var fixture=false
    private var paused=false
    private var attempts=[Int]()
    func exercise(_ book:Book) async throws {
        fixture=true
        paused=true
        let first=PageJob(id:book.id,index:0,scale:1,paint:true,fast:false)
        rejectKey=first.at(5).key
        focus(book,first,revision:1){_ in}
        while attempts.isEmpty {await Task.yield()}
        focus(book,first.at(1),revision:2){_ in}
        focus(book,first.at(3),revision:3){_ in}
        paused=false
        await idle()
        guard attempts == [0,3,4,5,6], cached(first.key) != nil,
              cached(first.at(4).key) == nil,cached(first.at(5).key) == nil,
              !completed.contains(first.at(5)),failed.contains(first.at(5)),completed.contains(first.at(6)),
              log().contains("diskFailure p=6 "),
              log().contains("retain p=4 "), log().contains("cancel outOfRange p=3 ") else {throw Issue("priority or failure handling: "+log())}
        focus(book,first.at(4),revision:4){_ in}
        await idle()
        guard let sample=cached(first.key) else {throw Issue("fixture missing")}
        memory.setObject(sample,forKey:first.at(5).key as NSString)
        focus(book,first.at(5),revision:5){_ in}
        await idle()
        guard !completed.contains(first.at(5)),failed.contains(first.at(5)) else {throw Issue("RAM-only counted")}
        guard attempts.count==5,log().contains("skip lowChroma") else {throw Issue("low chroma retried")}
    }
    #endif
    private func predict(_ img:UIImage,_ j:PageJob,_ book:Book,_ timing:PageTiming) async throws -> (UIImage,Int) {
        #if targetEnvironment(simulator)
        if fixture {
            attempts.append(j.index)
            while paused {await Task.yield()}
            if j.index==4 {throw LowChroma()}
            return (img,0)
        }
        #endif
        return try await Painter.shared.measured(img,job:j,cover:book.page(0),timing:timing) { text,fraction in
            Task { await self.report(j,text,fraction) }
        }
    }
    private func policy(_ job:PageJob,_ total:Int)->Int {
        let p=ProcessInfo.processInfo
        let heat=p.thermalState, power=p.isLowPowerModeEnabled
        var n=Self.window(heat,low:power)
        #if targetEnvironment(simulator)
        if fixture {n=5}
        #endif
        let actual=min(n,max(0,total-job.index-1))
        let reason=heat == .critical ? "critical" : power ? "lowPower" : heat == .serious ? "serious" : "normal"
        record("policy p=\(job.index+1) thermal=\(heat.rawValue) lowPower=\(power) reason=\(reason) limit=\(n) window=\(actual)")
        return actual
    }
    private func status() {
        guard let current else {return}
        let pages=(0..<cap).map{ current.at(current.index+1+$0) }
        let n=pages.filter{completed.contains($0)}.count
        let f=pages.filter{failed.contains($0)}.count
        send(.ahead("已预处理 \(n)/\(cap) 页"+(f>0 ? " · 跳过 \(f)" : "")))
    }
    private func plan(_ job:PageJob,_ limit:Int) {
        cap=limit
        let range=(0...cap).map{job.at(job.index+$0)}
        for old in pending where !range.contains(old) {
            record("cancel outOfRange \(old.label)")
            metrics[old]=nil
            queued[old]=nil
        }
        completed.formIntersection(range)
        failed.formIntersection(range)
        pending=[]
        for j in range where j != running && !completed.contains(j) && !failed.contains(j) {
            if j.paint && low.contains(j.index) {
                failed.insert(j)
                record("skip lowChroma \(j.label)")
                if j == job {send(.failed(LowChroma().localizedDescription))}
                continue
            }
            if queued[j] == nil {
                metrics[j]=PageTiming()
                queued[j]=now
                record("enqueue \(j.label)")
            } else { record("retain \(j.label)") }
            pending.append(j)
        }
        status()
    }
    private func hit(_ j:PageJob,_ timing:PageTiming)->Bool {
        let start=now
        let actual=effective(j)
        if j.coreML {timing.fallback=cpuFallback}
        let ram=memory.object(forKey:actual.key as NSString)
        let found=ram ?? cached(actual.key)
        timing.cache+=now-start
        guard let image=found else {return false}
        timing.tier=ram == nil ? "disk":"memory"
        let elapsed=ms(start)
        let type=ram == nil ? "磁盘" : "内存"
        record("hit \(actual.label) cache=\(type) readMs=\(elapsed)")
        if ram != nil && memoryOnly.contains(actual) {
            completed.remove(j)
            failed.insert(j)
            timing.disk="failed"
        } else {
            memoryOnly.remove(actual)
            failed.remove(j)
            completed.insert(j)
        }
        record("timing \(effective(j).label) \(timing.log)")
        if current == j {send(.ready(image,timing.details,timing.id))}
        return true
    }
    func focus(_ book:Book,_ job:PageJob?,revision:Int,send callback:@escaping Send) {
        guard revision>generation else {return}
        generation=revision
        notify=callback
        current=job
        guard let job else {
            for old in pending {record("cancel inactive \(old.label)")}
            metrics.removeAll()
            pending=[]; queued=[:]; completed=[]; failed=[]
            record("policy inactive window=0")
            return
        }
        if job.paint && !job.coreML {cpuFallback=nil}
        count=book.count
        completed.remove(job)
        failed.remove(job)
        plan(job,policy(job,count))
        // A cached page need not wait behind an unrelated prediction.
        let probe=metrics[job] ?? PageTiming()
        probe.queue=max(0,now-(queued[job] ?? now)-probe.cache)
        if pending.first == job && hit(job,probe) {
            metrics[job]=nil
            pending.removeFirst()
            queued[job]=nil
            if completed.contains(job) {record("complete cached \(job.label)")}
        }
        if !pumping {
            pumping=true
            Task { await self.drain(book) }
        }
    }
    private func report(_ j:PageJob,_ text:String,_ fraction:Double) {
        if running == j && current == j {send(.progress(text,fraction))}
    }
    private func drain(_ book:Book) async {
        defer {pumping=false}
        while let target=current {
            let limit=policy(target,count)
            if limit != cap {plan(target,limit)}
            guard !pending.isEmpty else {return}
            let j=pending.removeFirst()
            let timing=metrics.removeValue(forKey:j) ?? PageTiming()
            let enqueued=queued.removeValue(forKey:j) ?? now
            timing.queue=max(0,now-enqueued-timing.cache)
            let waited=ms(enqueued)
            record("start \(j.label) waitMs=\(waited) current=\(target.index+1)")
            if j.paint && low.contains(j.index) {
                failed.insert(j)
                record("skip lowChroma \(j.label)")
                if current == j {send(.failed(LowChroma().localizedDescription))}
                status()
                continue
            }
            if hit(j,timing) {
                if completed.contains(j) {record("complete cached \(j.label)")}
                status()
                continue
            }
            running=j
            do {
                let decodeStart=now
                guard book.missing?.contains(j.index) != true,
                      let img=PageAI.thumbnail(book.page(j.index),limit:2950) else {
                    throw Issue("原图缺失或损坏，请补下载")
                }
                timing.decode=now-decodeStart
                record("source \(j.label) local=true size=\(img.size)")
                let start=now
                var actual=effective(j)
                let result=try await predict(img,actual,book,timing)
                if j.coreML,let code=timing.fallback,cpuFallback == nil {
                    cpuFallback=code
                    record("coreMLFallback p=\(j.index+1) code=\(code) actual=CPU")
                }
                if timing.fallback != nil {actual.coreML=false}
                let elapsed=ms(start)
                let image=result.0
                let saveStart=now
                memory.setObject(image,forKey:actual.key as NSString,cost:Int(image.size.width*image.size.height*4))
                do {try save(image,actual.key);timing.disk="ok"}
                catch {timing.disk="failed";record("diskFailure \(j.label) code=\((error as NSError).code)")}
                timing.save=now-saveStart
                if timing.disk=="ok" {
                    memoryOnly.remove(actual)
                    failed.remove(j)
                    completed.insert(j)
                    record("complete \(actual.label) inferMs=\(result.1) processMs=\(elapsed) stale=\(j != current)")
                } else {
                    memoryOnly.insert(actual)
                    completed.remove(j)
                    failed.insert(j)
                }
                record("timing \(actual.label) \(timing.log)")
                if current == j {send(.ready(image,timing.details,timing.id))}
            } catch {
                record("timing failed \(j.label) \(timing.log)")
                if error is LowChroma {low.insert(j.index)}
                failed.insert(j)
                record("fail \(j.label) type=\(type(of:error)) code=\((error as NSError).code)")
                if j == current {
                    let hint=j.coreML && !(error is LowChroma) ? " · 可关闭 Core ML 重试" : ""
                    send(.failed(error.localizedDescription+hint))
                }
            }
            running=nil
            status()
            await Task.yield()
        }
    }
    func idle() async {
        while pumping {try? await Task.sleep(nanoseconds:10000000)}
    }
}

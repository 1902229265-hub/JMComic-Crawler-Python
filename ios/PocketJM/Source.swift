import SwiftUI

private struct EngineResult: Decodable {
    var title:String?
    var pages:[String?]?
    var warning:String?
    var error:String?
}

enum LocalEngine {
    static func folder(_ code:String) -> URL {
        Shelf.root.deletingLastPathComponent().appendingPathComponent("Resume").appendingPathComponent(code)
    }
    static func download(_ code:String, mode:Int32 = 0) throws -> Book {
        let fm = FileManager.default
        let key = code == "partial" ? "sample" : code
        guard key == "sample" || Routes.validNumber(key) == key else { throw Issue("编号无效") }
        var dir = folder(key)
        let old = Shelf.all().first { $0.pendingCode == key }
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try? dir.setResourceValues(flags)
        try Task.checkCancellation()
        let raw = PJRun(code,dir.path,mode)
        try Task.checkCancellation()
        let result = try JSONDecoder().decode(EngineResult.self,from:Data(raw.utf8))
        if let error = result.error { throw Issue(error) }
        guard let pages = result.pages,(1...2000).contains(pages.count) else { throw Issue("未返回可读页面") }
        var b = try Shelf.create(result.title ?? "JM "+code)
        do {
            let base = dir.resolvingSymlinksInPath().path+"/"
            var gaps = [Int]()
            for entry in pages {
                try Task.checkCancellation()
                guard let name = entry else { gaps.append(b.count); b.count += 1; continue }
                let url = dir.appendingPathComponent(name).resolvingSymlinksInPath()
                guard url.path.hasPrefix(base) else { throw Issue("文件路径无效") }
                do { try autoreleasepool {
                    let data = try Data(contentsOf:url,options:.mappedIfSafe)
                    try b.validateAndStore(data,at:b.count)
                } } catch is Issue {
                    gaps.append(b.count)
                    try? fm.removeItem(at:url)
                }
                b.count += 1
            }
            try Task.checkCancellation()
            guard gaps.count < b.count else { throw Issue("没有有效图片，请重试") }
            if !gaps.isEmpty {
                b.pendingCode = key
                b.missing = gaps
                b.warning = result.warning ?? "图片损坏，请补下载"
                if let old, old.count - (old.missing?.count ?? 0) > b.count - gaps.count {
                    throw Issue("本次仍有缺页，已保留原书和续传进度")
                }
            }
            try Shelf.commit(b)
            DiscoveryLinkIndex.record(b,code:key)
            if let old {
                DiscoveryLinkIndex.remove(old.id)
                let page = UserDefaults.standard.integer(forKey:old.key)
                UserDefaults.standard.set(min(page,b.count-1),forKey:b.key)
                try? fm.removeItem(at:old.folder)
            }
            if gaps.isEmpty { try? fm.removeItem(at:dir) }
            return b
        } catch { try? fm.removeItem(at:b.folder); throw error }
    }
    #if targetEnvironment(simulator)
    static func smoke() {
        if ProcessInfo.processInfo.arguments.contains("--loopback-transfers") {
            Task { @MainActor in
                let file = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("transfer-test.txt")
                let status: String
                do { status = "PASS" + (try await SimulatorTransfers.run()) }
                catch { status = "FAIL \(error.localizedDescription)" }
                try? status.write(to:file,atomically:true,encoding:.utf8)
            }
            return
        }
        guard ProcessInfo.processInfo.arguments.contains("--pocket-smoke") else {return}
        Task.detached {
            let fm = FileManager.default
            let dest = fm.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("smoke.txt")
            var status = "FAIL"
            do {
                PJWarm()
                try BackgroundDownloads.smokeRestore()
                try BackgroundDownloads.smokeLargeRecovery()
                try await AuthorizedCatalogSmoke.run()
                if #available(iOS 18.0,*) { try await PageTranslation.smoke() }
                try? fm.removeItem(at:folder("sample"))
                let partial = try download("partial")
                guard partial.missing == [1], partial.pendingCode == "sample",
                      fm.fileExists(atPath:partial.page(2).path) else { throw Issue("Missing gap") }
                for cbz in [true,false] {
                    if let unexpected = try? partial.imageArchive(cbz: cbz) {
                        try? fm.removeItem(at: unexpected.deletingLastPathComponent())
                        throw Issue("Incomplete book exported")
                    }
                }
                let repaired = try download("sample")
                guard repaired.pendingCode == nil, repaired.count == 3,
                      !fm.fileExists(atPath:partial.folder.path),
                      !fm.fileExists(atPath:folder("sample").path) else { throw Issue("Resume failed") }
                for cbz in [true, false] {
                    let url = try repaired.imageArchive(cbz: cbz)
                    defer { try? fm.removeItem(at: url.deletingLastPathComponent()) }
                    let picked = try await ComicPicker.smoke(url)
                    let copy = try Shelf.importFile(picked,allowDuplicate:true)
                    defer { try? fm.removeItem(at: copy.folder) }
                    guard copy.count == repaired.count else { throw Issue("Archive page count") }
                    for index in 0..<copy.count {
                        let original = try Data(contentsOf: repaired.page(index))
                        guard try Data(contentsOf: copy.page(index)) == original else { throw Issue("Archive page mismatch") }
                    }
                }
                try? fm.removeItem(at:repaired.folder)
                for mode:Int32 in [0,16] {
                    let b = try download("sample",mode:mode)
                    defer { try? fm.removeItem(at:b.folder) }
                    guard PJTotal() == 3, PJCount() == 3, PJLimit() == (mode == 0 ? 4 : mode), b.count == 3, Shelf.all().contains(where:{$0.id == b.id}),
                          UIImage(contentsOfFile:b.page(2).path) != nil else { throw Issue("sample invalid") }
                    if mode == 0 {
                        let fmt = UIGraphicsImageRendererFormat()
                        fmt.scale = 1
                        let input = UIGraphicsImageRenderer(size:CGSize(width:160,height:224),format:fmt).image { context in
                            UIColor.white.setFill()
                            context.fill(CGRect(x:0,y:0,width:160,height:224))
                            UIColor.black.setStroke()
                            for i in 1...12 {
                                let path = UIBezierPath(ovalIn:CGRect(x:i*7,y:i*11,width:85,height:90))
                                path.lineWidth = 2
                                path.stroke()
                            }
                        }
                        let docs = dest.deletingLastPathComponent()
                        guard Weights.scale.bundled && Weights.paint.bundled else { throw Issue("Bundle mismatch") }
                        let invalid = docs.appendingPathComponent("invalid.onnx")
                        try Data("broken".utf8).write(to:invalid)
                        guard (try? ModelImport.read(invalid)) == nil else {throw Issue("Accepted invalid weights")}
                        guard Ahead.window(.nominal,low:false)==5,
                              Ahead.window(.serious,low:false)==2,
                              Ahead.window(.fair,low:true)==1,
                              Ahead.window(.critical,low:true)==0 else {throw Issue("prefetch policy")}
                        let testBook=Book(id:UUID(),title:"Read ahead",count:7)
                        try fm.createDirectory(at:testBook.folder,withIntermediateDirectories:true)
                        defer {try? fm.removeItem(at:testBook.folder)}
                        for page in 0..<7 {try testBook.validateAndStore(input.pngData()!,at:page)}
                        let cpu=PageJob(id:testBook.id,index:0,scale:1,paint:true,fast:false)
                        var accelerated=cpu
                        accelerated.coreML=true
                        guard cpu.key != accelerated.key,accelerated.at(1).coreML else {throw Issue("provider key collision")}
                        let q=Ahead()
                        let first=PageJob(id:testBook.id,index:0,scale:2,paint:false,fast:true)
                        let p=ProcessInfo.processInfo
                        let limit=Ahead.window(p.thermalState,low:p.isLowPowerModeEnabled)
                        await q.focus(testBook,first,revision:1){_ in}
                        await q.idle()
                        if limit == Ahead.window(p.thermalState,low:p.isLowPowerModeEnabled) {
                            for page in 0...6 {
                                let hit=await q.cached(first.at(page).key)
                                guard (hit != nil) == (page<=limit) else {throw Issue("prefetch boundary")}
                            }
                        }
                        let cold=await q.log()
                        guard cold.contains("cacheHit=false"),cold.contains("disk=ok"),cold.contains("decodeMs=") else {throw Issue("cold timing")}
                        let warm=Ahead()
                        await warm.focus(testBook,first,revision:1){_ in}
                        await warm.idle()
                        let warmLog=await warm.log()
                        guard warmLog.contains("cacheHit=true tier=disk"),warmLog.contains("samMs=- generatorMs=- compositeMs=- saveMs=-") else {throw Issue("cache timing")}
                        status+=" timing-miss+disk"
                        status+=" ahead \(limit)"
                        try await q.save(input,"smoke")
                        guard let stored = await q.cached("smoke"), stored.size == input.size else {throw Issue("cache error")}
                        #if targetEnvironment(simulator)
                        try await Ahead().exercise(testBook)
                        status+=" priority+retain+skip+stale-save+disk-failure"
                        #endif
                        let fine=PageTiming()
                        let guided=try await Painter.shared.measured(input,job:cpu,cover:testBook.page(0),timing:fine,report:{_,_ in}).0
                        guard let sam=fine.sam,let gen=fine.generator,let ort=fine.ort,
                              sam>0,gen>0,abs(sam+gen-ort)<0.00001,(fine.composite ?? 0)>0 else {throw Issue("SAM timing")}
                        status+=" timing-SAM+generator+blend"
                        guard guided.size == input.size, Painter.colorCoverage(guided)>0.01 else {throw Issue("SAM color test failed")}
                        status+=" SAM512 + fast384"
                        var plain=cpu
                        plain.noSAM=true
                        let plainTiming=PageTiming()
                        guard plain.key != cpu.key,plain.at(2).noSAM else {throw Issue("noSAM cache collision")}
                        let plainImage=try PageAI().paint(input,cover:nil,fast:false,coreML:false,noSAM:true,timing:plainTiming)
                        guard plainImage.size==input.size,plainTiming.sam==nil,(plainTiming.generator ?? 0)>0 else {throw Issue("512 without SAM")}
                        status+=" noSAM512"
                        guard PageAI.fallbackCode(Issue("CoreML error -14")) == -14,
                              PageAI.fallbackCode(Issue("error -140")) == nil,
                              PageAI.fallbackCode(LowChroma()) == nil else {throw Issue("fallback matching")}
                        // Simulator refuses the provider at session creation. Exercise actual CPU retry.
                        let ml=PageJob(id:testBook.id,index:0,scale:1,paint:true,fast:true,coreML:true)
                        var fallbackCPU=ml
                        fallbackCPU.coreML=false
                        var one=testBook
                        one.count=1
                        let fallbackQueue=Ahead()
                        await fallbackQueue.focus(one,ml,revision:1){_ in}
                        await fallbackQueue.idle()
                        let cpuSaved=await fallbackQueue.cached(fallbackCPU.key)
                        let mlSaved=await fallbackQueue.cached(ml.key)
                        let fallbackLog=await fallbackQueue.log()
                        guard cpuSaved != nil,mlSaved == nil,fallbackLog.contains("coreMLFallback") else {throw Issue("CPU fallback cache")}
                        await fallbackQueue.focus(one,ml,revision:2){_ in}
                        await fallbackQueue.idle()
                        let replay=await fallbackQueue.log()
                        guard replay.contains("cacheHit=true") else {throw Issue("fallback replay")}
                        status+=" fallback-CPU+cache"
                        try await ColorTrace.smoke(testBook.page(0))
                        status+=" color-zip+highlight"
                        for model in [Weights.lite, .scale, .paint] {
                            guard model.ready else {throw Issue("Missing model")}
                            let factor = model == .paint ? 1 : 2
                            let started = ProcessInfo.processInfo.systemUptime
                            let quick=PageTiming()
                            let output = try await Painter.shared.apply(input,scale:factor,color:model == .paint,fast:model != .scale,timing:quick)
                            guard output.size.width == input.size.width * CGFloat(factor),
                                  let pixels = output.pngData(), pixels.count > 300 else { throw Issue("Invalid AI output") }
                            if model == .paint {
                                guard quick.sam==nil,(quick.generator ?? 0)>0,(quick.composite ?? 0)>0 else {throw Issue("fast timing")}
                                status+=" timing-fast"
                                let coverage = Painter.colorCoverage(output)
                                guard Painter.colorCoverage(input) < 0.001, coverage > 0.01 else { throw Issue("color test failed") }
                                status += String(format:" chroma %.2f%%",coverage*100)
                            }
                            let elapsed = ProcessInfo.processInfo.systemUptime - started
                            status += " " + model.rawValue + String(format:" %.3fs",elapsed)
                            if model == .lite {
                                let high = try await Painter.shared.apply(input,scale:4,color:false)
                                guard high.size.width == input.size.width * 4 else { throw Issue("4x failed") }
                            }
                            try await Painter.shared.remove(model)
                        }
                    }
                    let pdf = try b.pdf()
                    guard CGPDFDocument(pdf as CFURL)?.numberOfPages == 3 else { throw Issue("pdf invalid") }
                    try? fm.removeItem(at:pdf)
                }
                status = "PASS: resume + 2 x 3 pages + bookshelf + PDF + SR + color " + String(status.dropFirst(4))
            } catch { status = "FAIL "+error.localizedDescription }
            try? status.write(to:dest,atomically:true,encoding:.utf8)
        }
    }
    #endif
}

struct AddOnline: View {
    let initial:String
    var suggestion:String = ""
    @State private var code = ""
    @State private var showingDownloadLog = false
    @ObservedObject private var background = BackgroundDownloads.shared
    @AppStorage("downloadInBackground") private var backgroundEnabled = true
    @AppStorage("downloadHybrid") private var hybrid = true
    @AppStorage("downloadMode") private var mode = 0
    @AppStorage("lastSpeed") private var lastSpeed = ""
    @AppStorage("lastBackgroundSpeed") private var lastBackgroundSpeed = ""
    @State private var started = 0.0
    @State private var samples: [(time:Double, bytes:Double, pages:Int)] = []
    @State private var details = ""

    func refresh() {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - started
        let n = Int(PJCount()), total = Int(PJTotal())
        let bytes = Double(PJBytes())
        guard elapsed > 0.4 else { return }
        if n == 0 || PJStage() == 5 {
            let labels = ["准备下载引擎","正在连接漫画源","正在获取作品信息","正在获取章节","正在下载首张图片","正在保存到书架"]
            status = labels[min(5,max(0,Int(PJStage())))]
            details = String(format:"已用 %.1f 秒",elapsed)
            return
        }
        samples.append((now,bytes,n))
        while samples.count > 2 && now - samples[1].time >= 5 { samples.removeFirst() }
        let first = samples[0]
        let dt = max(0.01,now - first.time)
        let rate = Double(n - first.pages) / dt
        let mb = (bytes - first.bytes) / dt / 1_000_000
        let count = total >= n && total > 0 ? "\(n) / \(total)" : "\(n)"
        status = "已下载 \(count) 页 · 并发上限 \(PJLimit())"
        details = String(format:"%.2f MB/s · %.1f 页/秒 · 已用 %d 秒",mb,rate,Int(elapsed))
        if total > n && n >= 3 && rate > 0 {
            details += "\n预计还需 \(Int(ceil(Double(total-n)/rate))) 秒"
        }
    }
    @State private var status = ""
    @State private var stopping = false
    @State private var job:Task<Book,Error>?
    @FocusState private var editing: Bool
    @Environment(\.dismiss) private var dismiss
    let completed: (Book)->Void

    func stop() {
        guard let job else { return }
        stopping = true
        job.cancel()
        PJCancel()
        status = "正在停止…"
    }
    func run() {
        guard let id = Routes.validNumber(code) else {status = "请输入 1 至 9 位作品编号";return}
        guard background.job == nil, !background.busy else { return }
        editing = false
        // Legacy partials retain the original page mapping/resume directory.
        // A job snapshots its mode. Legacy foreground partials never change owners.
        if backgroundEnabled && initial.isEmpty {
            status = ""
            background.start(id,hybridMode:hybrid ? mode : nil)
            return
        }
        started = ProcessInfo.processInfo.systemUptime
        samples = [(started,0,0)]
        details = ""
        let selected = Int32(mode)
        stopping = false
        status = "正在获取作品…"
        let work = Task.detached(priority:.userInitiated) { try LocalEngine.download(id,mode:selected) }
        job = work
        Task { @MainActor in
            defer { job = nil; stopping = false }
            do {
                let book = try await work.value
                if book.pendingCode != nil { completed(book); dismiss(); return }
                let seconds = max(0.01, ProcessInfo.processInfo.systemUptime - started)
                lastSpeed = String(format:"上次完成 %d 页 · %.1f 秒 · 平均 %.2f 页/秒",book.count,seconds,Double(book.count)/seconds)
                lastSpeed += String(format:" · 首张 %.1f 秒",PJFirst())
                completed(book)
                dismiss()
            } catch {
                status = work.isCancelled ? "已暂停，重新输入相同编号可续传" : error.localizedDescription
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if background.job != nil || background.busy {
                    BackgroundJobControls(completed: completed)
                } else {
                Section {
                    TextField("输入作品编号",text:$code).keyboardType(.numberPad)
                        .focused($editing).font(.title2.monospacedDigit()).disabled(job != nil)
                    if initial.isEmpty {
                        Toggle("允许后台下载",isOn:$backgroundEnabled).disabled(job != nil)
                        if backgroundEnabled {
                            Toggle("混合下载（前台加速）",isOn:$hybrid).disabled(job != nil)
                        }
                    }
                    if !backgroundEnabled || hybrid || !initial.isEmpty {
                    Picker("下载并发",selection:$mode) {
                        Text("自动（推荐）").tag(0)
                        ForEach([2,4,8,12,16],id:\.self) { value in
                            Text("\(value) 页").tag(value)
                        }
                    }.disabled(job != nil)
                    }
                    Button { if job != nil { stop() } else { run() } } label: {
                        HStack {
                            if job != nil { ProgressView() }
                            Text(job == nil ? (initial.isEmpty ? "下载到书架" : "补下载") : "暂停并保留进度")
                        }.frame(maxWidth:.infinity)
                    }.buttonStyle(.borderedProminent).disabled(stopping || (job == nil && code.isEmpty))
                    if job != nil && !stopping && !details.isEmpty {
                        Text(details).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if !status.isEmpty {
                        Text(status).font(.callout).textSelection(.enabled)
                    }
                } footer: {
                    if backgroundEnabled && initial.isEmpty {
                        Text(hybrid ? "前台高速下载，切到后台时把待下载页交给 iOS。关闭混合下载可使用原系统模式。" : "全程由 iOS 调度下载。")
                        Text("请留在前台直到章节准备完成。锁屏或切后台后，系统可能延迟传输。")
                    } else { Text("高速前台模式，请保持应用在前台。") }
                    Text("仅保存你有权下载的作品。")
                }
                if !background.message.isEmpty { Text(background.message).font(.callout) }
                }
                Section {
                    if !lastSpeed.isEmpty { Text(lastSpeed).monospacedDigit() }
                    if !lastBackgroundSpeed.isEmpty { Text("后台："+lastBackgroundSpeed).monospacedDigit() }
                    Text("高速前台模式支持 16 并发和自动选线；后台传输由 iOS 调度。")
                    Label("本机运行 · jmcomic 2.7.16",systemImage:"iphone")
                    Text("下载完成后可离线阅读，也可在书架菜单导出 PDF。").foregroundStyle(.secondary)
                }.font(.footnote)
            }.navigationTitle("编号下载")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("下载诊断") { showingDownloadLog = true }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }.disabled(job != nil)
                }
            }
            .sheet(isPresented: $showingDownloadLog) { DownloadDiagnosticsView() }
            .interactiveDismissDisabled(job != nil)
            .onAppear { if code.isEmpty { code = initial.isEmpty ? suggestion:initial }; editing = initial.isEmpty && suggestion.isEmpty; DispatchQueue.global(qos:.userInitiated).async { PJWarm() } }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds:400000000)
                    if job != nil && !stopping {
                        refresh()
                    }
                }
            }
        }
    }
}

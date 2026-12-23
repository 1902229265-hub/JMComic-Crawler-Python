import SwiftUI

private struct EngineResult: Decodable {
    var title:String?
    var pages:[String]?
    var error:String?
}

enum LocalEngine {
    static func download(_ code:String) throws -> Book {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:dir) }
        try Task.checkCancellation()
        let raw = PJRun(code,dir.path)
        try Task.checkCancellation()
        let result = try JSONDecoder().decode(EngineResult.self,from:Data(raw.utf8))
        if let error = result.error { throw Issue(error) }
        guard let pages = result.pages,(1...2000).contains(pages.count) else { throw Issue("未返回可读页面") }
        var b = try Shelf.create(result.title ?? "JM "+code)
        do {
            let base = dir.resolvingSymlinksInPath().path+"/"
            for name in pages {
                try Task.checkCancellation()
                let url = dir.appendingPathComponent(name).resolvingSymlinksInPath()
                guard url.path.hasPrefix(base) else { throw Issue("文件路径无效") }
                try autoreleasepool {
                    let data = try Data(contentsOf:url,options:.mappedIfSafe)
                    try b.validateAndStore(data,at:b.count)
                }
                try? fm.removeItem(at:url)
                b.count += 1
            }
            try Task.checkCancellation()
            try Shelf.commit(b)
            return b
        } catch { try? fm.removeItem(at:b.folder); throw error }
    }
    #if targetEnvironment(simulator)
    static func smoke() {
        guard ProcessInfo.processInfo.arguments.contains("--pocket-smoke") else {return}
        DispatchQueue.global().async {
            let fm = FileManager.default
            let dest = fm.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("smoke.txt")
            var status = "FAIL"
            do {
                for _ in 0..<2 {
                    let b = try download("sample")
                    defer { try? fm.removeItem(at:b.folder) }
                    guard b.count == 3, Shelf.all().contains(where:{$0.id == b.id}),
                          UIImage(contentsOfFile:b.page(2).path) != nil else { throw Issue("sample invalid") }
                    let pdf = try b.pdf()
                    guard CGPDFDocument(pdf as CFURL)?.numberOfPages == 3 else { throw Issue("pdf invalid") }
                    try? fm.removeItem(at:pdf)
                }
                status = "PASS: 2 x 3 pages + bookshelf + PDF"
            } catch { status = "FAIL "+error.localizedDescription }
            try? status.write(to:dest,atomically:true,encoding:.utf8)
        }
    }
    #endif
}

struct AddOnline: View {
    @State private var code = ""
    @State private var progress = 0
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
        editing = false
        progress = 0
        stopping = false
        status = "正在获取作品…"
        let work = Task.detached(priority:.userInitiated) { try LocalEngine.download(id) }
        job = work
        Task { @MainActor in
            defer { job = nil; stopping = false }
            do {
                let book = try await work.value
                completed(book)
                dismiss()
            } catch {
                status = work.isCancelled ? "已取消" : error.localizedDescription
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("输入作品编号",text:$code).keyboardType(.numberPad)
                        .focused($editing).font(.title2.monospacedDigit()).disabled(job != nil)
                    Button { if job != nil { stop() } else { run() } } label: {
                        HStack {
                            if job != nil { ProgressView() }
                            Text(job == nil ? "下载到书架" : "停止下载")
                        }.frame(maxWidth:.infinity)
                    }.buttonStyle(.borderedProminent).disabled(stopping || (job == nil && code.isEmpty))
                    if !status.isEmpty {
                        Text(status).font(.callout).textSelection(.enabled)
                    }
                } footer: {
                    Text("下载时请保持应用在前台。仅保存你有权下载的作品。")
                }
                Section {
                    Label("本机运行 · jmcomic 2.7.16",systemImage:"iphone")
                    Text("下载完成后可离线阅读，也可在书架菜单导出 PDF。").foregroundStyle(.secondary)
                }.font(.footnote)
            }.navigationTitle("编号下载")
            .toolbar { Button("关闭") { dismiss() }.disabled(job != nil) }
            .interactiveDismissDisabled(job != nil)
            .onAppear { editing = true }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds:400000000)
                    if job != nil && !stopping {
                        let n = Int(PJCount())
                        if n > progress {progress = n; status = "已下载 \(n) 页"}
                    }
                }
            }
        }
    }
}

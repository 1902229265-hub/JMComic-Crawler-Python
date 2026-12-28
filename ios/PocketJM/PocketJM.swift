import SwiftUI
import UniformTypeIdentifiers

@main
struct PocketJMApp: App {
    @UIApplicationDelegateAdaptor(BackgroundAppDelegate.self) private var appDelegate
    init() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("PocketJM-Export", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for entry in entries {
                if let date = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   Date().timeIntervalSince(date) > 86400 { try? fm.removeItem(at: entry) }
            }
        }
        #if targetEnvironment(simulator)
        LocalEngine.smoke()
        #endif
    }
    var body: some Scene { WindowGroup { Home().tint(Color(red:0.13,green:0.55,blue:0.46)) } }
}
struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}
struct Share: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context:Context) -> UIActivityViewController { UIActivityViewController(activityItems:[url],applicationActivities:nil) }
    func updateUIViewController(_ uiViewController:UIActivityViewController,context:Context) {}
}
struct Home: View {
    @ObservedObject private var background = BackgroundDownloads.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var catalog = false
    @State private var books = Shelf.all()
    @State private var opened: Book?
    @State private var removing: Book?
    @State private var file: SharedFile?
    @State private var importing = false
    @State private var resumeCode = ""
    @State private var online = false
    @State private var errorText = ""
    @State private var working = ""
    @State private var revision = 0
    @AppStorage("night") var night = false
    enum ExportFormat { case pdf, zip, cbz }
    func export(_ b:Book, format: ExportFormat = .pdf) {
        working = format == .pdf ? "生成 PDF…" : "打包漫画原图…"
        Task {
            defer { working = "" }
            do {
                let url = try await Task.detached {
                    if format != .pdf { return try b.imageArchive(cbz: format == .cbz) }
                    return try b.pdf()
                }.value
                file = SharedFile(url:url)
            } catch { errorText = error.localizedDescription }
        }
    }
    func row(_ b:Book) -> some View {
        HStack(spacing:14) {
            PageView(book:b,index:0,cover:true).frame(width:76,height:106).clipShape(RoundedRectangle(cornerRadius:8)).onTapGesture { opened = b }
            VStack(alignment:.leading,spacing:9) {
                Text(b.title).font(.headline).lineLimit(2)
                Text("第 \(UserDefaults.standard.integer(forKey:b.key)+1) 页 / 共 \(b.count) 页").font(.caption).foregroundStyle(.secondary)
                if let code = b.pendingCode {
                    Text(b.warning ?? "有缺页").foregroundStyle(.orange).font(.caption)
                    Button("补下载 · "+code) { resumeCode = code; online = true }.buttonStyle(.borderless).disabled(background.job != nil || background.busy)
                }
                Button("继续阅读") { opened = b }.buttonStyle(.borderless)
            }
            Spacer()
            Menu {
                Button("导出漫画 CBZ") { export(b, format: .cbz) }
                Button("导出原图 ZIP") { export(b, format: .zip) }
                Button("导出 PDF") { export(b) }
                Button("从头阅读") { UserDefaults.standard.removeObject(forKey:b.key); opened = b }
                Button("删除",role:.destructive) { removing = b }
            } label: { Image(systemName:"ellipsis.circle").font(.title2).frame(width:40,height:44) }
        }
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment:.leading,spacing:14) {
                        Label("Pocket JM",systemImage:"books.vertical.fill").font(.title2.bold()).foregroundStyle(.white)
                        HStack {
                            Button("导入漫画") { importing = true }.buttonStyle(.borderedProminent).tint(.orange).foregroundColor(.black)
                            Button {
                                resumeCode = ""; online = true
                            } label: {
                                Text(background.job == nil ? "编号下载" : "下载 · \(background.job?.sizes.count ?? 0)/\(background.job?.pages.count ?? 0)")
                            }.buttonStyle(.bordered).tint(.white)
                        }
                        Button {
                            catalog = true
                        } label: {
                            Label("多源搜索",systemImage:"magnifyingglass")
                        }.buttonStyle(.bordered).tint(.white)
                    }.padding(.vertical,10)
                }.listRowBackground(Color(red:0.07,green:0.25,blue:0.22))
                Section("本机书架 · \(books.count)") {
                    if books.isEmpty { Text("从「文件」导入压缩包或图片目录，保存后即可离线阅读。").foregroundStyle(.secondary) }
                    ForEach(books) { b in row(b) }.id(revision)
                }
            }.navigationTitle("我的书架")
            .toolbar { Button { night.toggle() } label: { Image(systemName:night ? "sun.max":"moon") } }
            .disabled(!working.isEmpty)
            .overlay { if !working.isEmpty { ProgressView(working).padding(24).background(.regularMaterial,in:RoundedRectangle(cornerRadius:16)) } }
        }.preferredColorScheme(night ? .dark : nil)
        .fileImporter(isPresented:$importing,allowedContentTypes:[.zip,UTType(filenameExtension:"cbz") ?? .data,.folder]) { result in
            working = "导入中…"
            Task {
                defer { working = "" }
                do {
                    let url = try result.get()
                    let b = try await Task.detached { try Shelf.importFile(url) }.value
                    books.insert(b,at:0)
                } catch { errorText = error.localizedDescription }
            }
        }
        .fullScreenCover(item:$opened,onDismiss:{ revision += 1 }) { Reader(book:$0) }
        .onChange(of: scenePhase) { phase in
            if phase == .active { background.activate(); books = Shelf.all() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pocketDownloadCommitted)) { _ in books = Shelf.all() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in background.activate() }
        .sheet(isPresented:$catalog) { CatalogSearchView() }
        .sheet(isPresented:$online) { AddOnline(initial:resumeCode) { _ in books = Shelf.all() } }
        .sheet(item:$file) { item in
            Share(url:item.url)
        }
        .alert("提示",isPresented:Binding(get:{ !errorText.isEmpty },set:{ if !$0 { errorText = "" } })) { Button("知道了") {} } message: { Text(errorText) }
        .confirmationDialog("删除本机副本？",isPresented:Binding(get:{ removing != nil },set:{ if !$0 { removing = nil } }),titleVisibility:.visible,presenting:removing) { b in
            Button("删除",role:.destructive) {
                do {
                    try FileManager.default.removeItem(at:b.folder)
                    UserDefaults.standard.removeObject(forKey:b.key)
                    if let code = b.pendingCode, Routes.validNumber(code) == code {
                        try? FileManager.default.removeItem(at:LocalEngine.folder(code))
                    }
                    books.removeAll { $0.id == b.id }
                } catch { errorText = error.localizedDescription }
            }
        }
    }
}

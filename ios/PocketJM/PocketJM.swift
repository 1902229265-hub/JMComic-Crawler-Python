import SwiftUI
import UniformTypeIdentifiers
import os

@main
struct PocketJMApp: App {
    @UIApplicationDelegateAdaptor(BackgroundAppDelegate.self) private var appDelegate
    init() {
        Task.detached(priority:.utility) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("PocketJM-Export", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for entry in entries {
                if let date = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   Date().timeIntervalSince(date) > 86400 { try? fm.removeItem(at: entry) }
            }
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
// Keep a provider grant alive even while a previous import or export finishes.
// Shelf.importFile balances its own, shorter read scope and coordinates the actual read.
private final class IncomingComic {
    let url: URL
    private let granted: Bool
    init(_ url: URL) {
        self.url = url
        granted = url.startAccessingSecurityScopedResource()
    }
    deinit { if granted { url.stopAccessingSecurityScopedResource() } }
}

struct Home: View {
    @ObservedObject private var background = BackgroundDownloads.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var catalog = false
    @State private var books:[Book] = []
    @State private var shelfRevision = 0
    @State private var opened: Book?
    @State private var removing: Book?
    @State private var file: SharedFile?
    @State private var selection: ComicSelection?
    @State private var incoming: [IncomingComic] = []
    @State private var importStatus = ""
    @State private var showNotice = false
    @State private var importTask: Task<Book,Error>?
    @State private var resumeCode = ""
    @State private var online = false
    @State private var errorText = ""
    @State private var working = ""
    @State private var revision = 0
    @AppStorage("night") var night = false
    private func reloadBooks() {
        shelfRevision += 1
        let expected = shelfRevision
        Task {
            let started = ProcessInfo.processInfo.systemUptime
            let result = await Task.detached(priority:.utility) { Shelf.all() }.value
            if expected == shelfRevision {
                books = result
                let ms = (ProcessInfo.processInfo.systemUptime-started)*1000
                Logger(subsystem:"app.pocketjm.reader",category:"Performance").info("shelfLoad books=\(result.count) ms=\(ms)")
            }
        }
    }
    @MainActor private func receive(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            guard url.isFileURL else { throw Issue("仅支持本机或「文件」提供的文档") }
            guard incoming.count < 8 else { throw Issue("导入队列已满，请稍后再试") }
            incoming.append(IncomingComic(url))
            if !working.isEmpty { importStatus = "已加入导入队列 · \(incoming.count) 个待处理" }
            beginImport()
        } catch {
            importStatus = "导入失败：" + error.localizedDescription
            errorText = importStatus
        }
    }
    @MainActor private func beginImport() {
        guard working.isEmpty, importTask == nil, !incoming.isEmpty else { return }
        let entry = incoming.removeFirst()
        importStatus = "正在读取「\(entry.url.lastPathComponent)」…"
        working = "正在读取并校验漫画…"
        let task = Task.detached(priority:.userInitiated) { try Shelf.importFile(entry.url) }
        importTask = task
        Task { @MainActor in
            defer {
                importTask = nil
                working = ""
                beginImport()
            }
            do {
                let book = try await task.value
                importStatus = "已导入「\(book.title)」· \(book.count) 页"
                reloadBooks()
            } catch is CancellationError { importStatus = "已取消导入" }
            catch {
                importStatus = "导入失败：" + error.localizedDescription
                errorText = importStatus
            }
        }
    }
    @ViewBuilder private var incomingNotice: some View {
        if showNotice && !importStatus.isEmpty {
            Text(importStatus).font(.callout).padding(10).background(.regularMaterial,in:Capsule())
                .allowsHitTesting(false)
        }
    }
    enum ExportFormat { case pdf, zip, cbz }
    func export(_ b:Book, format: ExportFormat = .pdf) {
        working = format == .pdf ? "生成 PDF…" : "打包漫画原图…"
        Task {
            defer { working = ""; beginImport() }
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
                Text(b.title).font(.headline).lineLimit(2).accessibilityIdentifier("book." + b.title)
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
                            Button { importStatus = ""; selection = .file } label: {
                                Label("导入文件",systemImage:"square.and.arrow.down")
                            }.buttonStyle(.borderedProminent).tint(.orange).foregroundColor(.black)
                                .accessibilityIdentifier("import.file")
                            Button {
                                resumeCode = ""; online = true
                            } label: {
                                Text(background.job == nil ? "编号下载" : (background.job?.planComplete == false ? "下载 · 已接收 \(background.job?.sizes.count ?? 0) 页" : "下载 · \(background.job?.sizes.count ?? 0)/\(background.job?.pages.count ?? 0)"))
                            }.buttonStyle(.bordered).tint(.white)
                        }
                        Button { importStatus = ""; selection = .folder } label: {
                            Label("导入图片文件夹", systemImage:"folder")
                        }.buttonStyle(.bordered).tint(.white)
                            .accessibilityIdentifier("import.folder")
                        Button { catalog = true } label: {
                            Label("授权目录 / 链接导入",systemImage:"link")
                        }.buttonStyle(.bordered).tint(.white)
                        if !importStatus.isEmpty { Text(importStatus).font(.callout).foregroundStyle(.white).accessibilityIdentifier("import.status") }
                    }.padding(.vertical,10)
                }.listRowBackground(Color(red:0.07,green:0.25,blue:0.22))
                Section("本机书架 · \(books.count)") {
                    if books.isEmpty { Text("从「文件」导入ZIP、CBZ、PDF 或图片目录，保存后即可离线阅读。").foregroundStyle(.secondary) }
                    ForEach(books) { b in row(b) }.id(revision)
                }
            }.navigationTitle("我的书架")
            .toolbar { Button { night.toggle() } label: { Image(systemName:night ? "sun.max":"moon") } }
            .disabled(!working.isEmpty)
            .overlay {
                if !working.isEmpty {
                    VStack(spacing:12) {
                        ProgressView(working)
                        if let importTask { Button("取消导入") { importTask.cancel() } }
                    }.padding(24).background(.regularMaterial,in:RoundedRectangle(cornerRadius:16))
                }
            }
        }.preferredColorScheme(night ? .dark : nil)
        .onOpenURL { url in
            showNotice = opened != nil || online || catalog
            receive(.success(url))
        }
        .onChange(of: importStatus) { status in
            guard showNotice else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if importStatus == status { showNotice = false }
            }
        }
        .sheet(item:$selection) { kind in
            ComicPicker(kind:kind) { result in
                selection = nil
                // UIKit can dismiss the sheet before delivering the delegate callback.
                if let result { receive(result) }
            }
        }
        .fullScreenCover(item:$opened,onDismiss:{ revision += 1 }) { Reader(book:$0).overlay(alignment:.top) { incomingNotice } }
        .onChange(of: scenePhase) { phase in
            if phase == .active { background.foreground(); reloadBooks() }
            else if phase == .background { background.enteredBackground() }
        }
        .task {
            #if targetEnvironment(simulator)
            do { try PickerFixtures.prepareIfRequested() }
            catch { errorText = error.localizedDescription }
            #endif
            reloadBooks()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pocketDownloadCommitted)) { _ in reloadBooks() }
        .sheet(isPresented:$catalog) { AuthorizedCatalogView().overlay(alignment:.bottom) { incomingNotice } }
        .sheet(isPresented:$online) { AddOnline(initial:resumeCode) { _ in reloadBooks() }.overlay(alignment:.bottom) { incomingNotice } }
        .sheet(item:$file) { item in
            Share(url:item.url)
        }
        .alert("提示",isPresented:Binding(get:{ !errorText.isEmpty },set:{ if !$0 { errorText = "" } })) { Button("知道了") {} } message: { Text(errorText) }
        .confirmationDialog("删除本机副本？",isPresented:Binding(get:{ removing != nil },set:{ if !$0 { removing = nil } }),titleVisibility:.visible,presenting:removing) { b in
            Button("删除",role:.destructive) {
                working = "删除本机副本…"
                shelfRevision += 1
                Task {
                    defer { working = ""; beginImport() }
                    do {
                        try await Task.detached(priority:.utility) {
                            try FileManager.default.removeItem(at:b.folder)
                            if let code = b.pendingCode, Routes.validNumber(code) == code {
                                try? FileManager.default.removeItem(at:LocalEngine.folder(code))
                            }
                        }.value
                        UserDefaults.standard.removeObject(forKey:b.key)
                        books.removeAll { $0.id == b.id }
                        reloadBooks()
                    } catch { errorText = error.localizedDescription }
                }
            }
        }
    }
}

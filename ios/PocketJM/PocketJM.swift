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
    let id: UUID
    let request: PickerRequest?
    private let granted: Bool
    init(_ url: URL, id: UUID, request: PickerRequest?) {
        self.url = url
        self.id = id
        self.request = request
        granted = url.startAccessingSecurityScopedResource()
    }
    deinit { if granted { url.stopAccessingSecurityScopedResource() } }

    // Run provider metadata lookups off the main thread, with the grant held.
    func metadata() -> (directory: Bool?, summary: String, display: String) {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentTypeKey, .fileSizeKey])
        let ext = url.pathExtension.lowercased()
        let known = ["zip", "cbz", "pdf"].contains(ext) ? ext.uppercased() : "文件"
        let directory = values?.isDirectory ?? (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory)
        let kind = directory == true ? "图片文件夹" : known
        let type = values?.contentType?.identifier ?? "未知"
        var display = kind
        if directory != true, let size = values?.fileSize {
            display += " · " + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        }
        let bytes = values?.fileSize.map { String($0) } ?? "未知"
        let scope = granted ? "已取得" : "未取得或不需要"
        let summary = "\(kind) · UTType=\(type) · 字节=\(bytes) · 安全作用域=\(scope)"
        return (directory, summary, display)
    }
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
    @State private var selection: PickerRequest?
    @State private var pendingPicker: PickerRequest?
    @State private var noticeID: UUID?
    @State private var showingDiagnostics = false
    @StateObject private var diagnostics = PickerDiagnostics()
    @AppStorage("import.copyFiles") private var copyFiles = true
    @AppStorage("import.compatibleTypes") private var compatibleTypes = false
    @State private var readingSince = Date()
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
    @MainActor private func choose(_ kind: ComicSelection) {
        guard selection == nil else { return }
        if let previous = pendingPicker {
            diagnostics.record(previous.id, "上次选择未收到回调，已开始新请求")
        }
        let request = PickerRequest(kind, copyFiles: copyFiles, compatibility: compatibleTypes)
        diagnostics.record(request.id, request.description + " · 等待系统回调")
        importStatus = ""
        showNotice = false
        noticeID = request.id
        pendingPicker = request
        selection = request
    }
    @MainActor private func finishPicker(_ request: PickerRequest, _ result: Result<URL, Error>?) {
        guard pendingPicker?.id == request.id else {
            diagnostics.record(request.id, "收到已过期请求的回调，已忽略")
            return
        }
        pendingPicker = nil
        selection = nil
        let elapsed = String(format: "%.2f 秒", Date().timeIntervalSince(request.started))
        guard let result else {
            diagnostics.record(request.id, "收到取消回调 · 未选中内容，无法获取文件类型 · 等待 " + elapsed)
            if noticeID == request.id { importStatus = request.kind.emptyMessage }
            return
        }
        switch result {
        case .success:
            diagnostics.record(request.id, "已收到 didPickDocumentsAt · 选中 1 项 · 等待 " + elapsed)
        case .failure(let error):
            diagnostics.record(request.id, "已收到 didPickDocumentsAt · 结果无效 · " + PickerDiagnostics.reason(error) + " · 等待 " + elapsed)
        }
        receive(result, id: request.id, request: request)
    }
    @MainActor private func pickerClosed() {
        // UIKit may dismiss before delivering the URL. A missing callback is a
        // notice, not a timeout: still accept a late result for this request.
        guard selection == nil, let request = pendingPicker else { return }
        if noticeID == request.id { importStatus = "正在等待系统返回选择结果…" }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard pendingPicker?.id == request.id else { return }
            diagnostics.record(request.id, "选择器已关闭，尚未收到选中或取消回调")
            if noticeID == request.id {
                importStatus = request.kind.emptyMessage + "系统尚未返回结果。"
            }
        }
    }
    @MainActor private func receive(_ result: Result<URL, Error>, id: UUID, request: PickerRequest? = nil) {
        noticeID = id
        do {
            let url = try result.get()
            guard url.isFileURL else { throw Issue("仅支持本机或「文件」提供的文档") }
            guard incoming.count < 8 else { throw Issue("导入队列已满，请稍后再试") }
            incoming.append(IncomingComic(url, id: id, request: request))
            diagnostics.record(id, "已取得 1 项，加入队列 · 待处理 \(incoming.count) 项")
            if !working.isEmpty { importStatus = "已加入导入队列 · \(incoming.count) 个待处理" }
            beginImport()
        } catch {
            diagnostics.record(id, "接收失败 · " + PickerDiagnostics.reason(error))
            importStatus = "导入失败：" + error.localizedDescription
            errorText = importStatus
        }
    }
    @MainActor private func beginImport() {
        guard working.isEmpty, importTask == nil, !incoming.isEmpty else { return }
        let entry = incoming.removeFirst()
        noticeID = entry.id
        readingSince = Date()
        importStatus = "正在读取「\(entry.url.lastPathComponent)」…"
        working = entry.request?.asCopy == true ? "已收到副本，正在读取文件信息…" : "正在读取文件信息…"
        diagnostics.record(entry.id, "开始读取文件类型和大小")
        let task = Task.detached(priority:.userInitiated) { () throws -> Book in
            let info = entry.metadata()
            await MainActor.run {
                diagnostics.record(entry.id, "开始校验 · " + info.summary)
                working = "正在读取并校验漫画…\n" + info.display
            }
            try Task.checkCancellation()
            if let request = entry.request {
                guard let directory = info.directory else { throw Issue("无法识别文件或目录，请确认已下载并允许访问") }
                try request.kind.check(isDirectory: directory)
            }
            await MainActor.run { diagnostics.record(entry.id, "开始解析、完整性检查和入库") }
            return try Shelf.importFile(entry.url)
        }
        importTask = task
        Task { @MainActor in
            defer {
                importTask = nil
                working = ""
                beginImport()
            }
            do {
                let book = try await task.value
                diagnostics.record(entry.id, "导入成功 · \(book.count) 页")
                importStatus = "已导入「\(book.title)」· \(book.count) 页"
                reloadBooks()
            } catch is CancellationError {
                diagnostics.record(entry.id, "已取消导入")
                importStatus = "已取消导入"
            }
            catch {
                diagnostics.record(entry.id, "导入失败 · " + PickerDiagnostics.reason(error))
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
                        HStack {
                            Label("Pocket JM",systemImage:"books.vertical.fill").font(.title2.bold()).foregroundStyle(.white)
                            Spacer()
                            Button { showingDiagnostics = true } label: {
                                Label("导入诊断", systemImage: "doc.text.magnifyingglass").font(.footnote)
                            }.buttonStyle(.bordered).tint(.white).accessibilityIdentifier("import.diagnostics")
                        }
                        HStack {
                            Button { choose(.file) } label: {
                                Label("导入文件",systemImage:"square.and.arrow.down")
                            }.buttonStyle(.borderedProminent).tint(.orange).foregroundColor(.black)
                                .accessibilityIdentifier("import.file")
                            Button {
                                resumeCode = ""; online = true
                            } label: {
                                Text(background.job == nil ? "编号下载" : (background.job?.planComplete == false ? "下载 · 已接收 \(background.job?.sizes.count ?? 0) 页" : "下载 · \(background.job?.sizes.count ?? 0)/\(background.job?.pages.count ?? 0)"))
                            }.buttonStyle(.bordered).tint(.white)
                        }
                        Button { choose(.folder) } label: {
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
                        if let importTask {
                            Text(readingSince, style: .timer).font(.caption.monospacedDigit())
                            Button("取消导入") { importTask.cancel() }
                        }
                    }.padding(24).background(.regularMaterial,in:RoundedRectangle(cornerRadius:16))
                }
            }
        }.preferredColorScheme(night ? .dark : nil)
        .onOpenURL { url in
            let id = UUID()
            diagnostics.record(id, "外部打开或「文件」共享 · 已收到 onOpenURL 回调")
            showNotice = opened != nil || online || catalog || showingDiagnostics
            receive(.success(url), id: id)
        }
        .onChange(of: importStatus) { status in
            guard showNotice else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if importStatus == status { showNotice = false }
            }
        }
        .sheet(item: $selection, onDismiss: pickerClosed) { request in
            PickerSheet(request: request, diagnostics: diagnostics) { result in
                finishPicker(request, result)
            }.id(request.id)
        }
        .sheet(isPresented: $showingDiagnostics) {
            PickerDiagnosticsView(diagnostics: diagnostics, copyFiles: $copyFiles, compatibility: $compatibleTypes)
                .overlay(alignment: .bottom) { incomingNotice }
        }
        .fullScreenCover(item:$opened,onDismiss:{ revision += 1 }) { Reader(book:$0).overlay(alignment:.top) { incomingNotice } }
        .onChange(of: scenePhase) { phase in
            if phase == .active { background.foreground(); reloadBooks() }
            else if phase == .background { background.enteredBackground() }
        }
        .task {
            #if targetEnvironment(simulator)
            do { try await PickerFixtures.prepareIfRequested() }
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

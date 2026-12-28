import SwiftUI
import Translation
import Vision
import UniformTypeIdentifiers

private final class ModelDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let update:@Sendable (Int64)->Void
    init(_ update:@escaping @Sendable (Int64)->Void) { self.update = update }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didFinishDownloadingTo location:URL) {}
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didWriteData bytesWritten:Int64,totalBytesWritten:Int64,totalBytesExpectedToWrite:Int64) {
        if totalBytesWritten > 150000000 { downloadTask.cancel() }
        if (totalBytesWritten-bytesWritten)/262144 != totalBytesWritten/262144 { update(totalBytesWritten) }
    }
}

private struct Frost:ViewModifier {
    @ViewBuilder func body(content:Content) -> some View {
        if #available(iOS 16.4,*) { content.presentationBackground(.ultraThinMaterial) }
        else { content }
    }
}

struct ReadingTools: View {
    let queue:Ahead
    let pageURL:URL
    let pageNumber:Int
    @AppStorage("colorML170") private var coreML=false
    @State private var diagnostics=""
    @Binding var scale:Int
    @Binding var paint:Bool
    @Binding var night:Bool
    @Binding var fast:Bool
    @Binding var noSAM:Bool
    @State private var bytes:Int64 = 0
    @State private var downloadID = UUID()
    @Environment(\.dismiss) var dismiss
    @State private var installed = Set(Weights.allCases.filter{$0.ready})
    @State private var busy:Weights?
    @State private var importing = false
    @State private var checking = false
    @State private var notice = ""
    @State private var showNotice = false
    func picked(_ url:URL?) {
        importing = false
        guard let url else { return }
        checking = true
        Task {
            defer { checking = false; showNotice = true }
            do {
                let models = try await Task.detached(priority:.userInitiated) { try ModelImport.read(url) }.value
                installed.formUnion(models)
                notice = models.map{$0 == .paint ? "自动上色" : "精细超分"}.sorted().joined(separator:"、") + "已就绪，请在上方开启。"
            } catch {
                installed = Set(Weights.allCases.filter{$0.ready})
                notice = error.localizedDescription
            }
        }
    }
    @State private var message = ""
    @State private var task:Task<Void,Never>?
    func load(_ w:Weights) {
        busy = w; message = "正在连接模型站…"
        bytes = 0
        let ticket = UUID()
        downloadID = ticket
        let observer = ModelDownload { n in
            Task { @MainActor in
                if downloadID == ticket && busy == w {
                    bytes = n
                    message = String(format:"已下载 %.1f MB",Double(n)/1000000)
                }
            }
        }
        task = Task {
            defer { busy = nil; task = nil }
            do {
                let job = Task.detached {
                        let config = URLSessionConfiguration.ephemeral
                        config.timeoutIntervalForRequest = 18
                        config.timeoutIntervalForResource = 150
                        let session = URLSession(configuration:config)
                        defer { session.invalidateAndCancel() }
                        let (temp,response) = try await session.download(from:w.url,delegate:observer)
                        defer { try? FileManager.default.removeItem(at:temp) }
                        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Issue("模型下载失败，请从文件导入") }
                        try w.install(temp)
                }
                try await withTaskCancellationHandler(operation:{ try await job.value },onCancel:{ job.cancel() })
                installed.insert(w)
                if w == .scale { fast = false; scale = 2 } else { paint = true }
                message = "已校验并开启。点「完成」查看效果。"
            } catch { message = Task.isCancelled ? "已取消" : error.localizedDescription + " 可从文件导入，或直接使用内置快速超分。" }
        }
    }
    @ViewBuilder private func choice(_ text:String,_ selected:Bool,action:@escaping ()->Void) -> some View {
        Button(action:action) {
            HStack(spacing:5) {
                if selected { Image(systemName:"checkmark.circle.fill") }
                Text(text).font(.subheadline.bold())
            }.frame(maxWidth:.infinity,minHeight:44)
                .foregroundColor(selected ? .white : .primary)
                .background(selected ? Color(red:0.02,green:0.42,blue:0.35) : Color.secondary.opacity(0.1),in:RoundedRectangle(cornerRadius:14))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
    private var panel:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Label("超分与上色",systemImage:"sparkles").font(.headline)
                Spacer()
                Text(fast ? "内置 · 免下载" : "精细 · 较慢").font(.caption.bold()).foregroundStyle(.secondary)
            }
            HStack { choice("原图",scale == 1){scale = 1}; choice("2×",scale == 2){scale = 2}; choice("4×",scale == 4){scale = 4} }
            HStack {
                choice("快速",fast){fast = true}
                choice("精细",!fast){
                    if installed.contains(.scale) { fast = false }
                    else { message = "请先在下方获取精细超分模型。" }
                }
            }
            Divider()
            if installed.contains(.paint) {
                Toggle("AI 自动上色",isOn:$paint)
            } else {
                Text("缺少内置上色模型，请重新安装完整版")
            }
            Toggle("夜间阅读",isOn:$night)
            Text("快速 2× 使用 ArtCNN。快速上色 384px，精细上色 512px + SAM。预处理后 5 页，发热时减至 2 页，低电量模式 1 页。按住页面查看原图。").font(.caption).foregroundStyle(.secondary)
            if busy != nil && bytes > 0 {
                ProgressView(value:min(1,Double(bytes)/(busy == .paint ? 66122218 : 17900000)))
            }
            if !message.isEmpty { Text(message).font(.footnote.bold()) }
            if busy != nil && task != nil { Button("取消下载"){task?.cancel()}.buttonStyle(.bordered) }
        }.padding(16).background(.thinMaterial,in:RoundedRectangle(cornerRadius:24))
            .overlay(RoundedRectangle(cornerRadius:24).stroke(.white.opacity(0.42)))
    }
    var body:some View {
        NavigationStack {
            Form {
                Section {
                    if installed.contains(.scale) && installed.contains(.paint) {
                        Label("全部模型已就绪 · 可离线使用",systemImage:"checkmark.circle.fill").foregroundStyle(.teal)
                    } else {
                        Button { importing = true } label: {
                            Label("从文件导入模型 ZIP 或 ONNX",systemImage:"folder.badge.plus")
                                .frame(maxWidth:.infinity,minHeight:38)
                        }.buttonStyle(.borderedProminent).disabled(busy != nil || checking)
                    }
                    if checking { ProgressView("正在校验模型文件…") }
                }
                Section { panel.listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
                Section {
                    ForEach([Weights.paint, .scale],id:\.self) { w in
                        HStack {
                            VStack(alignment:.leading) {
                                Text(w.title)
                                Text(w == .scale ? "Real-ESRGAN Anime 6B" : "Manga Light · CC BY-NC-SA 4.0").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if w.bundled {
                                Label("已内置",systemImage:"checkmark.circle.fill").foregroundStyle(.teal)
                            } else if installed.contains(w) {
                                Menu {
                                    Button("移除模型",role:.destructive) {
                                        if w == .scale { fast = true } else { paint = false }
                                        busy = w
                                        Task {
                                            defer { busy = nil }
                                            do { try await Painter.shared.remove(w); installed.remove(w); message = "" }
                                            catch { message = error.localizedDescription }
                                        }
                                    }
                                } label: { Label("已安装",systemImage:"checkmark.circle") }.disabled(busy != nil)
                            } else if busy == w {
                                ProgressView()
                                Button("取消"){task?.cancel()}.buttonStyle(.borderless)
                            } else {
                                Menu {
                                    Button("下载并开启"){load(w)}
                                    ShareLink(item:w.url){Label("分享模型链接",systemImage:"square.and.arrow.up")}
                                } label: { Label("获取",systemImage:"arrow.down.circle") }.disabled(busy != nil)
                            }
                        }
                    }

                } header:{Text("本机模型")} footer:{
                    Text("所有图像处理都在本机完成。内置模型无需导入，精细模式处理较慢。")
                }
                #if !targetEnvironment(simulator)
                Section("上色后端") {
                    Toggle("尝试 Core ML 加速",isOn:$coreML)
                    Text("实验选项，默认关闭。快速上色及精细识别分别尝试使用 Core ML，部分运算可能仍由 CPU 完成。切换后请用同一页对比推理时间和画质。").font(.caption)
                }
                #endif
                if !fast && paint {
                    Toggle("精细（无 SAM）",isOn:$noSAM)
                }
                ColorExportView(url:pageURL,page:pageNumber,fast:fast,coreML:coreML,noSAM:!fast && noSAM).id("\(pageNumber)-\(fast)-\(coreML)-\(noSAM)")
                Section("本次阅读诊断") {
                    Button("生成队列日志") { Task { diagnostics=await queue.log() } }
                    if !diagnostics.isEmpty { ShareLink(item:diagnostics) { Label("分享日志",systemImage:"square.and.arrow.up") } }
                    Text("记录页码、温控、缓存及推理时间。退出阅读器后清除。").font(.caption)
                }
                Section("翻译") {
                    Text("点阅读页右上角的文字气泡图标（iOS 18 起）。通过系统文字识别和翻译生成简中对照，可能需要下载系统语言包。").font(.footnote)
                }
            }.disabled(checking).scrollContentBackground(.hidden)
                .background(LinearGradient(colors:[Color.mint.opacity(0.22),Color.clear,Color.teal.opacity(0.14)],startPoint:.topLeading,endPoint:.bottomTrailing).ignoresSafeArea())
                .navigationTitle("阅读设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成"){dismiss()}.disabled(busy != nil || checking) }
        }.modifier(Frost()).interactiveDismissDisabled(busy != nil || checking)
        .sheet(isPresented:$importing) { ModelPicker(result:picked) }
        .alert("模型导入",isPresented:$showNotice) { Button("知道了") {} } message: {Text(notice)}
    }
}

@available(iOS 18.0,*)
struct PageTranslation: View {
    let url:URL
    @Environment(\.dismiss) var dismiss
    @AppStorage("readerSource") var lang = "ja"
    @State private var lines:[String] = []
    @State private var translated:[String] = []
    @State private var status = ""
    @State private var config:TranslationSession.Configuration?
    @State private var retry = 0
    static func recognize(_ url:URL,_ lang:String) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [lang == "ja" ? "ja-JP" : lang == "ko" ? "ko-KR" : "en-US"]
        try VNImageRequestHandler(url:url,options:[:]).perform([request])
        return (request.results ?? []).compactMap{$0.topCandidates(1).first?.string}.filter{!$0.isEmpty}
    }
    var body:some View {
        NavigationStack {
            List {
                Picker("原文",selection:$lang) {
                    Text("日语").tag("ja")
                    Text("英语").tag("en")
                    Text("韩语").tag("ko")
                }.pickerStyle(.segmented)
                if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
                ForEach(lines.indices,id:\.self) { i in
                    VStack(alignment:.leading,spacing:6) {
                        Text(lines[i]).font(.callout).foregroundStyle(.secondary)
                        if translated.indices.contains(i) { Text(translated[i]) }
                    }.textSelection(.enabled)
                }
                Button("重新识别"){retry += 1}
            }.navigationTitle("当前页 · 简中对照").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成"){dismiss()} }
            .task(id:lang+String(retry)) {
                config = nil; lines = []; translated = []; status = "正在识别文字…"
                let language = lang, path = url
                do {
                    let result = try await Task.detached { try Self.recognize(path,language) }.value
                    try Task.checkCancellation()
                    lines = result
                    guard !result.isEmpty else { status = "没有识别到文字，试试切换原文语言。"; return }
                    status = "正在翻译 \(result.count) 行…"
                    config = .init(source:Locale.Language(identifier:language),target:Locale.Language(identifier:"zh-Hans"))
                } catch { if !Task.isCancelled {status = error.localizedDescription} }
            }
            .translationTask(config) { session in
                let source = lines, language = lang, generation = retry
                guard !source.isEmpty else {return}
                do {
                    let inputs = source.enumerated().map { TranslationSession.Request(sourceText:$0.element,clientIdentifier:String($0.offset)) }
                    let results = try await session.translations(from:inputs)
                    guard !Task.isCancelled, language == lang, generation == retry else {return}
                    var output = Array(repeating:"",count:source.count)
                    for item in results {
                        if let id = item.clientIdentifier, let i = Int(id), output.indices.contains(i) { output[i] = item.targetText }
                    }
                    translated = output
                    status = "按识别顺序显示，竖排和手写字可能有误。"
                } catch {
                    if !Task.isCancelled && language == lang && generation == retry { status = "翻译未完成，请检查系统语言包。"+error.localizedDescription }
                }
            }
        }
    }
}

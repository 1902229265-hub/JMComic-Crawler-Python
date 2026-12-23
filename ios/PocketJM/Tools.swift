import SwiftUI
import Translation
import Vision
import UniformTypeIdentifiers

struct ReadingTools: View {
    @Binding var scale:Int
    @Binding var paint:Bool
    @Binding var night:Bool
    @Environment(\.dismiss) var dismiss
    @State private var installed = Set(Weights.allCases.filter{$0.ready})
    @State private var busy:Weights?
    @State private var importing = false
    @State private var chosen = Weights.scale
    @State private var message = ""
    @State private var task:Task<Void,Never>?
    func load(_ w:Weights, file:URL? = nil) {
        busy = w; message = ""
        task = Task {
            defer { busy = nil; task = nil }
            do {
                let job = Task.detached {
                    if let url = file {
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        try w.install(url)
                    } else {
                        let (temp,response) = try await URLSession.shared.download(from:w.url)
                        defer { try? FileManager.default.removeItem(at:temp) }
                        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Issue("模型下载失败，请从文件导入") }
                        try w.install(temp)
                    }
                }
                try await withTaskCancellationHandler(operation:{ try await job.value },onCancel:{ job.cancel() })
                installed.insert(w)
                if w == .scale { scale = 2 } else { paint = true }
                message = "已校验并开启。点「完成」查看效果。"
            } catch { message = Task.isCancelled ? "已取消" : error.localizedDescription }
        }
    }
    var body:some View {
        NavigationStack {
            Form {
                Section {
                    Picker("AI 超分",selection:$scale) {
                        Text("关闭").tag(1)
                        Text("2×").tag(2)
                        Text("4×").tag(4)
                    }.disabled(!installed.contains(.scale))
                    Toggle("AI 自动上色",isOn:$paint).disabled(!installed.contains(.paint))
                    Toggle("夜间阅读",isOn:$night)
                } header: { Text("阅读效果") } footer: {
                    Text("按当前页处理，长边最多 4096 像素。按住页面对比原图，松开恢复。原文件和 PDF 不会改变。")
                }
                Section {
                    ForEach(Weights.allCases,id:\.self) { w in
                        HStack {
                            VStack(alignment:.leading) {
                                Text(w.title)
                                Text(w == .scale ? "Real-ESRGAN Anime 6B" : "Manga Colorization V2").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if installed.contains(w) {
                                Menu {
                                    Button("移除模型",role:.destructive) {
                                        if w == .scale { scale = 1 } else { paint = false }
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
                                    Button("从文件导入"){chosen = w; importing = true}
                                    ShareLink(item:w.url){Label("分享模型链接",systemImage:"square.and.arrow.up")}
                                } label: { Label("获取",systemImage:"arrow.down.circle") }.disabled(busy != nil)
                            }
                        }
                    }
                    if !message.isEmpty { Text(message).font(.footnote) }
                } header:{Text("本机模型")} footer:{
                    Text("模型来自 Hugging Face，建议使用 Wi-Fi。首次获取后可离线处理，不上传漫画。大图可能耗时较长。")
                }
                Section("翻译") {
                    Text("在阅读页右上角选择「翻译当前页」。通过系统文字识别和翻译生成简中对照，可能需要下载系统语言包。").font(.footnote)
                }
            }.navigationTitle("阅读设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成"){dismiss()}.disabled(busy != nil) }
        }.interactiveDismissDisabled(busy != nil)
        .fileImporter(isPresented:$importing,allowedContentTypes:[.data]) { result in
            if case .success(let file) = result { load(chosen,file:file) }
        }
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

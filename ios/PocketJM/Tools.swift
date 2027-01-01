import SwiftUI
import Translation
import Vision
import UniformTypeIdentifiers
import ImageIO
import CryptoKit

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
    @AppStorage("experimentalPanelReader23") private var panels = false
    @AppStorage(PanelFocusPreference.dim) private var focusDim = true
    @AppStorage(PanelFocusPreference.strength) private var focusStrength = PanelFocusPreference.initialStrength
    @AppStorage("reader.panel.order") private var panelOrder = 0
    @AppStorage("reader.panel.leftFirst") private var panelLeft = false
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
    // The existing quickAI preference is shared by scaling and painting.
    // Show its alternative control only for scale-only reading.
    private func modeSelector(_ title: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.subheadline.weight(.semibold))
            HStack {
                choice("快速", fast) { fast = true }.accessibilityIdentifier(id + ".fast")
                choice("精细", !fast) {
                    if installed.contains(.scale) { fast = false }
                    else { message = "请先在下方获取精细超分模型。" }
                }.accessibilityIdentifier(id + ".fine")
            }
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle("夜间阅读", isOn: $night)
            Divider()
            Label("超分辨率", systemImage: "viewfinder").font(.headline)
            HStack {
                choice("原图", scale == 1) { scale = 1 }
                choice("2×", scale == 2) { scale = 2 }
                choice("4×", scale == 4) { scale = 4 }
            }
            if !paint && scale > 1 {
                modeSelector("超分模式", id: "scale.mode")
            }
            Divider()
            if installed.contains(.paint) {
                Toggle("AI 自动上色", isOn: $paint).accessibilityIdentifier("paint.enabled")
            } else {
                Text("缺少内置上色模型，请重新安装完整版")
            }
            modeSelector("上色模式", id: "paint.mode")
                .disabled(!paint)
                .saturation(paint ? 1 : 0)
                .opacity(paint ? 1 : 0.44)
            if paint && scale > 1 {
                Text("超分和上色共享快速、精细模式。").font(.caption).foregroundStyle(.secondary)
            }
            Text("快速 2× 使用 ArtCNN。快速上色 384px，精细上色 512px + SAM。预处理后 5 页，发热时减至 2 页，低电量模式 1 页。按住页面查看原图。").font(.caption).foregroundStyle(.secondary)
            if busy != nil && bytes > 0 {
                ProgressView(value:min(1,Double(bytes)/(busy == .paint ? 66122218 : 17900000)))
            }
            if !message.isEmpty { Text(message).font(.footnote.bold()) }
            if busy != nil && task != nil { Button("取消下载"){task?.cancel()}.buttonStyle(.bordered) }
        }.padding(16).background(.thinMaterial,in:RoundedRectangle(cornerRadius:24))
            .overlay(RoundedRectangle(cornerRadius:24).stroke(.white.opacity(0.42)))
    }
    private var focusSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("聚焦压暗", isOn: $focusDim)
                .accessibilityIdentifier("reader.panels.dim")
            VStack(spacing: 4) {
                HStack {
                    Text("压暗强度")
                    Spacer()
                    Text(focusStrength, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().foregroundStyle(.secondary)
                }.font(.subheadline)
                Slider(value: $focusStrength, in: 0...1, step: 0.05)
                    .accessibilityLabel("压暗强度")
                    .accessibilityValue(Text(focusStrength, format: .percent.precision(.fractionLength(0))))
                    .accessibilityIdentifier("reader.panels.strength")
            }
            .disabled(!focusDim)
            .opacity(focusDim ? 1 : 0.45)
        }
    }

    var body:some View {
        NavigationStack {
            Form {
                Section { panel.listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
                Section {
                    Toggle("分镜阅读（实验）", isOn: $panels)
                        .accessibilityIdentifier("reader.panels.enabled")
                    if panels {
                        focusSettings
                        DisclosureGroup("高级") {
                            Picker("分镜顺序", selection: $panelOrder) {
                                Text("自动").tag(0)
                                Text("按行").tag(1)
                                Text("按列").tag(2)
                            }
                            Picker("起读方向", selection: $panelLeft) {
                                Text("右起").tag(false)
                                Text("左起").tag(true)
                            }
                        }
                        Text("自动识别双列四格。点右侧下一格，左侧上一格，中间显示或隐藏控制栏。双击切换整页。识别慢或不确定时保留整页。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("RF-DETR · forkger · Apache 2.0")
                }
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
                Section("高级设置 · 上色后端") {
                    Toggle("尝试 Core ML 加速",isOn:$coreML)
                    Text("实验选项，默认关闭。快速上色及精细识别分别尝试使用 Core ML，部分运算可能仍由 CPU 完成。切换后请用同一页对比推理时间和画质。").font(.caption)
                }
                #endif
                if !fast && paint {
                    Section("精细模式选项") { Toggle("精细（无 SAM）",isOn:$noSAM) }
                }
                ColorExportView(url:pageURL,page:pageNumber,fast:fast,coreML:coreML,noSAM:!fast && noSAM).id("\(pageNumber)-\(fast)-\(coreML)-\(noSAM)")
                Section("本次阅读诊断") {
                    Button("生成队列日志") { Task { diagnostics=await queue.log() } }
                    if !diagnostics.isEmpty { ShareLink(item:diagnostics) { Label("分享日志",systemImage:"square.and.arrow.up") } }
                    Text("记录页码、温控、缓存、推理及分镜检测与版式判断耗时。退出阅读器后清除。").font(.caption)
                }
                Section("翻译") {
                    Text("点阅读页右上角「更多」中的「翻译当前页」（iOS 18 起）。通过系统文字识别和翻译生成简中对照，可能需要下载系统语言包。").font(.footnote)
                }
            }.disabled(checking).scrollContentBackground(.hidden)
                .background(LinearGradient(colors:[Color.mint.opacity(0.22),Color.clear,Color.teal.opacity(0.14)],startPoint:.topLeading,endPoint:.bottomTrailing).ignoresSafeArea())
                .navigationTitle("阅读设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成"){dismiss()}.disabled(busy != nil || checking).accessibilityIdentifier("settings.done") }
        }.modifier(Frost()).interactiveDismissDisabled(busy != nil || checking)
        .sheet(isPresented:$importing) { ModelPicker(result:picked) }
        .alert("模型导入",isPresented:$showNotice) { Button("知道了") {} } message: {Text(notice)}
    }
}

@available(iOS 18.0,*)
struct PageTranslation: View {
    private struct TextRegion: Codable, Sendable {
        let original: String
        let x: Double
        let y: Double
        let width: Double
        let height: Double
        var translated: String = ""
    }
    let url: URL
    @Environment(\.dismiss) var dismiss
    @AppStorage("readerSource") var lang = "ja"
    @State private var regions: [TextRegion] = []
    @State private var status = ""
    @State private var config: TranslationSession.Configuration?
    @State private var retry = 0
    @State private var overlay = true
    @State private var selected: Int?
    @State private var image: UIImage?
    @State private var cacheURL: URL?
    @State private var generation = UUID()

    private static func recognize(_ url: URL, _ lang: String) throws -> [TextRegion] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [lang == "ja" ? "ja-JP" : lang == "ko" ? "ko-KR" : "en-US"]
        let source = CGImageSourceCreateWithURL(url as CFURL,nil)
        let props = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0,0,nil) as? [CFString:Any] }
        let orientation = CGImagePropertyOrientation(rawValue: (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1) ?? .up
        try VNImageRequestHandler(url:url,orientation:orientation,options:[:]).perform([request])
        return (request.results ?? []).prefix(200).compactMap { observation in
            guard let line = observation.topCandidates(1).first?.string, !line.isEmpty else { return nil }
            let box = observation.boundingBox.intersection(CGRect(x:0,y:0,width:1,height:1))
            guard !box.isNull, box.width > 0, box.height > 0 else { return nil }
            // Vision coordinates originate at the bottom left; SwiftUI at the top left.
            return TextRegion(original: String(line.prefix(4000)), x: box.minX, y: 1-box.maxY,
                              width: box.width, height: box.height)
        }
    }
    private static func preview(_ url:URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source,0,[
                  kCGImageSourceCreateThumbnailFromImageAlways:true,
                  kCGImageSourceCreateThumbnailWithTransform:true,
                  kCGImageSourceThumbnailMaxPixelSize:2000
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage:cg)
    }
    private static func cache(_ url:URL, _ lang:String) throws -> URL {
        let fm = FileManager.default
        let root = fm.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("PageTranslationsV1")
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        let data = try Data(contentsOf:url,options:.mappedIfSafe)
        let digest = SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
        return root.appendingPathComponent(digest+"-"+lang+"-zh-Hans.json")
    }
    private static func writeCache(_ rows:[TextRegion], to url:URL) {
        // Bounded, disposable local cache. Never place translated text in exported comics.
        guard let data = try? JSONEncoder().encode(rows), data.count <= 256*1024 else { return }
        try? data.write(to:url, options:.atomic)
        let fm = FileManager.default
        let root = url.deletingLastPathComponent()
        if let items = try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.contentModificationDateKey]) {
            let sorted = items.sorted {
                let left = (try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let right = (try? $1.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return left > right
            }
            for old in sorted.dropFirst(80) { try? fm.removeItem(at:old) }
        }
    }
    #if targetEnvironment(simulator)
    @MainActor static func smoke() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:folder) }
        let source = folder.appendingPathComponent("text.png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size:CGSize(width:640,height:400),format:format).pngData { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x:0,y:0,width:640,height:400))
            ("HELLO WORLD" as NSString).draw(at:CGPoint(x:40,y:55),withAttributes:[
                .font:UIFont.systemFont(ofSize:50,weight:.bold),.foregroundColor:UIColor.black
            ])
        }
        try data.write(to:source)
        let rows = try recognize(source,"en")
        guard let row = rows.first(where:{$0.original.uppercased().contains("HELLO")}),
              row.x >= 0, row.y >= 0, row.x+row.width <= 1.001,
              row.y+row.height <= 1.001, row.y < 0.5,
              preview(source) != nil else { throw Issue("Vision text/coordinates fixture") }
        let english = try cache(source,"en")
        let japanese = try cache(source,"ja")
        defer { try? fm.removeItem(at:english); try? fm.removeItem(at:japanese) }
        guard english != japanese else { throw Issue("Translation cache language collision") }
        var translated = row
        translated.translated = "你好，世界"
        writeCache([translated],to:english)
        let decoded = try JSONDecoder().decode([TextRegion].self,from:Data(contentsOf:english))
        guard decoded.first?.translated == translated.translated, try Data(contentsOf:source) == data else {
            throw Issue("Translation cache round trip or original changed")
        }
    }
    #endif
    private struct RegionOverlay: View {
        let region: TextRegion
        let canvas: CGSize
        let action: () -> Void
        private var boxWidth: CGFloat { min(canvas.width,max(42,canvas.width*CGFloat(region.width))) }
        private var boxHeight: CGFloat { min(canvas.height,max(25,canvas.height*CGFloat(region.height))) }
        private var fontSize: CGFloat { min(17,max(9,canvas.height*CGFloat(region.height)*0.7)) }
        private var center: CGPoint {
            let x = canvas.width*CGFloat(region.x+region.width/2)
            let y = canvas.height*CGFloat(region.y+region.height/2)
            return CGPoint(x:min(canvas.width-boxWidth/2,max(boxWidth/2,x)),
                           y:min(canvas.height-boxHeight/2,max(boxHeight/2,y)))
        }
        var body: some View {
            Button(action:action) {
                Text(region.translated)
                    .font(.system(size:fontSize))
                    .foregroundStyle(Color.black)
                    .lineLimit(3)
                    .minimumScaleFactor(0.65)
                    .padding(3)
                    .frame(width:boxWidth,height:boxHeight)
                    .background(Color.white.opacity(0.92),in:RoundedRectangle(cornerRadius:3))
            }
            .buttonStyle(.plain)
            .position(center)
            .accessibilityLabel(region.translated)
        }
    }
    private func translatedPage(_ image:UIImage) -> some View {
        GeometryReader { geometry in
            ZStack(alignment:.topLeading) {
                Image(uiImage:image).resizable().scaledToFit()
                    .frame(width:geometry.size.width,height:geometry.size.height)
                ForEach(regions.indices,id:\.self) { index in
                    if !regions[index].translated.isEmpty {
                        RegionOverlay(region:regions[index],canvas:geometry.size) { selected = index }
                    }
                }
            }.clipped()
        }.aspectRatio(image.size.width/max(1,image.size.height),contentMode:.fit)
    }
    private var controls: some View {
        VStack(spacing: 12) {
            Picker("原文", selection: $lang) {
                Text("日语").tag("ja")
                Text("英语").tag("en")
                Text("韩语").tag("ko")
            }
            .pickerStyle(.segmented)
            Picker("显示方式", selection: $overlay) {
                Text("原图译文覆盖").tag(true)
                Text("文字对照").tag(false)
            }
            .pickerStyle(.segmented)
        }
    }

    private struct TextPair: View {
        let region: TextRegion
        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                Text(region.original).font(.callout).foregroundStyle(.secondary)
                if !region.translated.isEmpty { Text(region.translated) }
            }
            .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        if overlay, let image {
            translatedPage(image)
            if let selected, regions.indices.contains(selected) {
                TextPair(region: regions[selected])
            }
            Text("触碰译文查看完整内容；可切换文字对照。不会修改原图。")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            ForEach(regions.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 6) {
                    TextPair(region: regions[index])
                    Divider()
                }
            }
        }
    }

    private var scrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                controls
                if !status.isEmpty {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
                pageContent
                Button("重新识别") { retry += 1 }
            }
            .padding()
        }
    }

    @MainActor
    private func recognizePage() async {
        let token = UUID()
        generation = token
        config = nil
        regions = []
        selected = nil
        status = "正在识别文字…"
        let language = lang
        let path = url
        let bypass = retry > 0
        do {
            let result = try await Task.detached { () throws -> ([TextRegion], UIImage?, URL?, Bool) in
                let localCache = try? Self.cache(path,language)
                let preview = Self.preview(path)
                if !bypass, let localCache, let data = try? Data(contentsOf:localCache),
                   let rows = try? JSONDecoder().decode([TextRegion].self,from:data), !rows.isEmpty {
                    return (rows,preview,localCache,true)
                }
                return (try Self.recognize(path,language),preview,localCache,false)
            }.value
            try Task.checkCancellation()
            guard generation == token else { return }
            regions = result.0
            image = result.1
            cacheURL = result.2
            if result.3 {
                status = "已读取本地译文缓存。"
                return
            }
            guard !regions.isEmpty else {
                status = "没有识别到文字，试试切换原文语言。"
                return
            }
            status = "正在翻译 \(regions.count) 个文字区域…"
            config = .init(source: Locale.Language(identifier:language), target: Locale.Language(identifier:"zh-Hans"))
        } catch {
            if !Task.isCancelled && generation == token { status = error.localizedDescription }
        }
    }

    @MainActor
    private func translatePage(_ session: TranslationSession) async {
        let source = regions
        let token = generation
        guard !source.isEmpty else { return }
        do {
            let inputs: [TranslationSession.Request] = source.enumerated().map { entry in
                TranslationSession.Request(sourceText: entry.element.original, clientIdentifier: String(entry.offset))
            }
            let results = try await session.translations(from: inputs)
            guard !Task.isCancelled, generation == token else { return }
            var output = source
            for item in results {
                if let id = item.clientIdentifier, let index = Int(id), output.indices.contains(index) {
                    output[index].translated = item.targetText
                }
            }
            regions = output
            let completed = output.filter { !$0.translated.isEmpty }.count
            status = completed == output.count
                ? "翻译完成；竖排、手写字和文字排版可能有误。"
                : "翻译完成 \(completed)/\(output.count) 个区域，其余保留原文。"
            if let cacheURL, completed == output.count { Self.writeCache(output,to:cacheURL) }
        } catch {
            if !Task.isCancelled && generation == token {
                status = "翻译未完成，请检查系统语言包。"+error.localizedDescription
            }
        }
    }

    private var navigationContent: some View {
        scrollContent
            .navigationTitle("当前页 · 简中翻译")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
    }

    var body: some View {
        NavigationStack {
            navigationContent
                .task(id: lang + String(retry)) { await recognizePage() }
                .translationTask(config) { session in
                    await translatePage(session)
                }
        }
    }
}

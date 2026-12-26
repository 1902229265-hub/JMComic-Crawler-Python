import SwiftUI
import ImageIO

final class RenderProgress: ObservableObject {
    @Published var text = ""
    @Published var value:Double = 0
    @Published var busy = false
    var token = UUID()
    var page = -1
    var began = Date()
    func begin(_ index:Int) -> UUID {
        token = UUID(); page = index; began = Date()
        text = "准备当前页"; value = 0; busy = true
        return token
    }
    func reset() { token = UUID(); busy = false; text = ""; value = 0 }
}

struct ProgressGlass: View {
    @ObservedObject var info:RenderProgress
    let page:Int
    let stop:()->Void
    var body:some View {
        if page == info.page && !info.text.isEmpty {
            HStack(spacing:12) {
                if info.busy { ProgressView().tint(.white) }
                VStack(alignment:.leading,spacing:5) {
                    HStack {
                        Text(info.text).lineLimit(2)
                        if info.busy {
                            Text(info.began,style:.timer).monospacedDigit().fixedSize()
                        }
                    }
                    if info.busy { ProgressView(value:info.value).tint(.mint) }
                }
                Spacer(minLength:0)
                Button(info.busy ? "停止" : "关闭",action:stop).buttonStyle(.bordered)
            }.font(.footnote.bold()).foregroundStyle(.white).padding(12)
                .background(.black.opacity(0.64),in:RoundedRectangle(cornerRadius:20))
                .background(.thinMaterial,in:RoundedRectangle(cornerRadius:20))
                .padding(.horizontal,16)
        }
    }
}
struct PageView: View {
    let book: Book
    let index: Int
    var cover = false
    var scale = 1
    var paint = false
    var active = false
    var fast = true
    var info:RenderProgress?
    @Environment(\.scenePhase) private var phase
    @State private var rendered:UIImage?
    @State private var comparing = false


    private var key:String { "\(book.id)-\(index)-\(scale)-\(paint)-\(fast)" }
    private static let cache:NSCache<NSString,UIImage> = {
        let c = NSCache<NSString,UIImage>()
        c.totalCostLimit = 84000000
        c.countLimit = 3
        return c
    }()
    @State private var image: UIImage?
    var body: some View {
        Group {
            if book.missing?.contains(index) == true {
                Color.secondary.opacity(0.10).frame(height:cover ? 100 : 180)
                    .overlay {
                        if cover { Image(systemName:"arrow.down.circle") }
                        else { Label("第 \(index+1) 个位置未下载，请在书架点「补下载」",systemImage:"arrow.down.circle").font(.footnote).padding() }
                    }
            } else if let image {
                Image(uiImage:comparing ? image : (rendered ?? image)).resizable()
                    .aspectRatio(image.size.width/image.size.height,contentMode:.fit)
                    .onLongPressGesture(minimumDuration:0.25,maximumDistance:12,perform:{},onPressingChanged:{ down in
                        if rendered != nil { comparing = down }
                    })
                    .overlay {
                        if comparing { Text("原图").padding(10).background(.regularMaterial,in:Capsule()) }
                    }
                    .task(id:key+"-\(active)-\(phase == .active)") {
                        comparing = false
                        rendered = Self.cache.object(forKey:key as NSString)
                        guard active, phase == .active, let info else { return }
                        info.reset()
                        guard paint || scale > 1 else { return }
                        let token = info.begin(index)
                        do {
                            if rendered == nil {rendered = await Ahead.shared.cached(key)}
                            try Task.checkCancellation()
                            let hit = rendered != nil
                            if !hit {
                            try await Task.sleep(nanoseconds:55000000)
                            let result = try await Painter.shared.apply(image,scale:scale,color:paint,fast:fast,cover:book.page(0)) { text,progress in
                                Task { @MainActor in
                                    if info.token == token && info.busy {
                                        info.text = text; info.value = progress
                                    }
                                }
                            }
                            try Task.checkCancellation()
                            guard info.token == token else { return }
                            rendered = result
                            Self.cache.setObject(result,forKey:key as NSString,cost:Int(result.size.width*result.size.height*4))
                            }
                            guard info.token == token else {return}
                            info.busy = false
                            let ms=Int(Date().timeIntervalSince(info.began)*1000)
                            info.text = "第 \(index+1) 页 · \(hit ? "缓存" : "处理") \(ms) ms"
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds:1300000000)
                                if info.token == token { info.reset() }
                            }
                            if !hit,let finished=rendered { await Ahead.shared.save(finished,key) }
                            try await Task.sleep(nanoseconds:120000000)
                            await Ahead.shared.prepare(book,after:index,scale:scale,paint:paint,fast:fast)
                        } catch {
                            if !Task.isCancelled && info.token == token {
                                info.busy = false; info.text = error.localizedDescription
                            }
                        }
                    }
            }
            else { Color.secondary.opacity(0.08).aspectRatio(0.72,contentMode:.fit).overlay(ProgressView()) }
        }.task(id:book.id) {
            let path = book.page(index)
            let size = cover ? 420 : 2950
            let decoded = await Task.detached(priority:.userInitiated) { () -> UIImage? in
                let params = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                              kCGImageSourceCreateThumbnailWithTransform:true,
                              kCGImageSourceThumbnailMaxPixelSize:size] as CFDictionary
                guard let s = CGImageSourceCreateWithURL(path as CFURL,nil),
                      let img = CGImageSourceCreateThumbnailAtIndex(s,0,params) else { return nil }
                return UIImage(cgImage:img)
            }.value
            if !Task.isCancelled { image = decoded }
        }.onDisappear { image = nil; rendered = nil }
    }
}
struct Offsets: PreferenceKey {
    static var defaultValue: [Int:CGFloat] = [:]
    static func reduce(value: inout [Int:CGFloat],nextValue:()->[Int:CGFloat]) {
        value.merge(nextValue(),uniquingKeysWith:{ _,b in b })
    }
}
struct Reader: View {
    let book: Book
    @AppStorage("night") var night = false
    @State private var current = 0
    @StateObject private var info = RenderProgress()
    @AppStorage("quickAI") private var fast = true
    @State private var tools = false
    @State private var translating = false
    @AppStorage("readerScale") private var scale = 1
    @AppStorage("readerColor") private var paint = false
    @State private var clean = false
    @State private var restored = false
    @Environment(\.dismiss) var dismiss
    var body: some View {
        ScrollViewReader { proxy in
            ZStack {
                ScrollView {
                    LazyVStack(spacing:0) {
                        ForEach(0..<book.count,id:\.self) { i in
                            PageView(book:book,index:i,scale:scale,paint:paint,active:current == i && !tools && !translating,fast:fast,info:info)
                                .background(GeometryReader { g in
                                    Color.clear.preference(key:Offsets.self,value:[i:g.frame(in:.named("pages")).minY])
                                }).id(i)
                        }
                        Color.clear.frame(height:180)
                    }
                }.coordinateSpace(name:"pages")
                .brightness(night ? -0.16 : 0)
                .onTapGesture { clean.toggle() }
                .onPreferenceChange(Offsets.self) { offsets in
                    guard restored, let i = offsets.filter({ $0.value < 115 }).keys.max() else { return }
                    current = i
                    UserDefaults.standard.set(i,forKey:book.key)
                }.onAppear {
                    let n = min(book.count-1,UserDefaults.standard.integer(forKey:book.key))
                    current = n
                    DispatchQueue.main.async {
                        proxy.scrollTo(n,anchor:.top)
                        restored = true
                    }
                }
                if !tools && !translating {
                    VStack {
                        Spacer()
                        ProgressGlass(info:info,page:current) {
                            if info.busy { paint = false; scale = 1 }
                            info.reset()
                        }.padding(.bottom,clean ? 12 : 80)
                    }
                }
                if !clean {
                    VStack {
                        HStack {
                            Button("书架") { dismiss() }
                            Spacer()
                            Text(book.title).lineLimit(1)
                            Spacer()
                            if #available(iOS 18.0,*) {
                                Button { translating = true } label: { Image(systemName:"character.bubble").frame(width:40,height:44) }.accessibilityLabel("翻译当前页")
                            }
                            Button { tools = true } label: {
                                Image(systemName:"ellipsis").font(.headline).frame(width:46,height:38)
                                    .background(.ultraThinMaterial,in:Capsule())
                                    .overlay(Capsule().stroke(.white.opacity(0.48)))
                            }.accessibilityLabel("阅读设置")
                        }.padding().background(.regularMaterial)
                        Spacer()
                        HStack {
                            Button { proxy.scrollTo(max(0,current-1),anchor:.top) } label: { Image(systemName:"chevron.left") }
                            if book.count>1 {
                                Slider(value:Binding(get:{ Double(current) },set:{ n in
                                    current = Int(n)
                                    proxy.scrollTo(Int(n),anchor:.top)
                                }),in:0...Double(book.count-1),step:1)
                            }
                            Text("\(current+1)/\(book.count)").font(.caption.monospacedDigit())
                            Button { proxy.scrollTo(min(book.count-1,current+1),anchor:.top) } label: { Image(systemName:"chevron.right") }
                        }.padding().background(.regularMaterial)
                    }
                }
            }
        }.background(night ? Color.black : Color(uiColor:.systemBackground))
        .preferredColorScheme(night ? .dark : nil).statusBarHidden(clean)
        .sheet(isPresented:$tools) { ReadingTools(scale:$scale,paint:$paint,night:$night,fast:$fast).presentationDetents([.fraction(0.80),.large]).presentationDragIndicator(.visible) }
        .sheet(isPresented:$translating) { if #available(iOS 18.0,*) { PageTranslation(url:book.page(current)) } }
    }
}

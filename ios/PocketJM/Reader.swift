import SwiftUI
import ImageIO

struct PageView: View {
    let book: Book
    let index: Int
    var cover = false
    var scale = 1
    var paint = false
    var active = false
    @State private var rendered:UIImage?
    @State private var comparing = false
    @State private var processing = false
    @State private var errorText = ""
    private var key:String { "\(book.id)-\(index)-\(scale)-\(paint)" }
    private static let cache:NSCache<NSString,UIImage> = {
        let c = NSCache<NSString,UIImage>()
        c.totalCostLimit = 84000000
        c.countLimit = 3
        return c
    }()
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image {
                Image(uiImage:comparing ? image : (rendered ?? image)).resizable()
                    .aspectRatio(image.size.width/image.size.height,contentMode:.fit)
                    .onLongPressGesture(minimumDuration:0.25,maximumDistance:12,perform:{},onPressingChanged:{ down in
                        if rendered != nil { comparing = down }
                    })
                    .overlay(alignment:.center) {
                        if processing || comparing || !errorText.isEmpty {
                            HStack {
                                if processing { ProgressView().tint(.white) }
                                Text(comparing ? "原图" : processing ? "AI 正在处理第 \(index+1) 页" : errorText)
                            }.font(.caption).foregroundStyle(.white).padding(10).background(.black.opacity(0.72),in:Capsule()).allowsHitTesting(false)
                        }
                    }
                    .task(id:key+"-\(active)") {
                        processing = false; errorText = ""; comparing = false
                        rendered = Self.cache.object(forKey:key as NSString)
                        guard active, rendered == nil, paint || scale > 1 else { return }
                        do {
                            try await Task.sleep(nanoseconds:300000000)
                            processing = true
                            let result = try await Painter.shared.apply(image,scale:scale,color:paint)
                            try Task.checkCancellation()
                            rendered = result
                            Self.cache.setObject(result,forKey:key as NSString,cost:Int(result.size.width*result.size.height*4))
                            processing = false
                        } catch {
                            if !Task.isCancelled { processing = false; errorText = error.localizedDescription }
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
                            PageView(book:book,index:i,scale:scale,paint:paint,active:current == i && !tools && !translating)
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
                if !clean {
                    VStack {
                        HStack {
                            Button("书架") { dismiss() }
                            Spacer()
                            Text(book.title).lineLimit(1)
                            Spacer()
                            Menu {
                                Button { tools = true } label: { Label("阅读设置 · AI 超分与上色",systemImage:"slider.horizontal.3") }
                                if #available(iOS 18.0,*) {
                                    Button { translating = true } label: { Label("翻译当前页",systemImage:"character.bubble") }
                                } else { Text("翻译需要 iOS 18 或更高版本") }
                                Button { night.toggle() } label: { Label(night ? "日间阅读" : "夜间阅读",systemImage:night ? "sun.max":"moon") }
                                if paint || scale > 1 {
                                    Button("恢复原图") { paint = false; scale = 1 }
                                }
                            } label: { Image(systemName:"ellipsis.circle").font(.title2).frame(width:44,height:44) }.accessibilityLabel("阅读设置")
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
        .sheet(isPresented:$tools) { ReadingTools(scale:$scale,paint:$paint,night:$night) }
        .sheet(isPresented:$translating) { if #available(iOS 18.0,*) { PageTranslation(url:book.page(current)) } }
    }
}

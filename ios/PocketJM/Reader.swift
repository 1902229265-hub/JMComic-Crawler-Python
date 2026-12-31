import SwiftUI
import ImageIO
import os

// Book covers are immutable once published; bounded cache avoids decoding them
// again on every shelf navigation or progress-driven view recreation.
private enum CoverCache {
    static let images: NSCache<NSString,UIImage> = {
        let cache = NSCache<NSString,UIImage>()
        cache.countLimit = 40
        cache.totalCostLimit = 24*1024*1024
        return cache
    }()
}

final class RenderProgress: ObservableObject {
    @Published var text = ""
    @Published var value:Double = 0
    @Published var busy = false
    @Published var output:(String,UIImage)?
    @Published var summary=""
    let queue=Ahead()
    var turn:(Int,Double)?
    var origin="activation"
    var started=0.0
    var attempt=""
    var displayed=false
    func markTurn(_ index:Int) {
        if turn?.0 != index {turn=(index,PageTiming.now)}
    }
    func measure(_ index:Int) {
        if let turn,turn.0==index {
            started=turn.1
            origin="turn"
        } else {
            started=PageTiming.now
            origin="activation"
        }
        turn=nil
        displayed=false
        attempt=""
    }
    @MainActor func presented(_ stamp:Double,_ expected:UUID,_ index:Int) {
        guard token==expected,page==index,!displayed,!attempt.isEmpty,stamp>=started else {return}
        displayed=true
        let elapsed=PageTiming.ms(stamp-started)
        let line="display p=\(index+1) attempt=\(attempt) revision=\(revision) origin=\(origin) totalMs=\(elapsed) endpoint=refreshEstimate"
        text+="\n\(origin=="turn" ? "翻页" : "激活")至显示 ≈ \(elapsed) ms"
        Task {await queue.displayLog(line)}
    }
    var revision=0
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
                        Text(info.text).lineLimit(info.busy ? 2 : nil).fixedSize(horizontal:false,vertical:true)
                        if info.busy {
                            Text(info.began,style:.timer).monospacedDigit().fixedSize()
                        }
                    }
                    if !info.summary.isEmpty { Text(info.summary).foregroundStyle(.mint) }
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
    var coreML=false
    var noSAM=false
    @ObservedObject var info=RenderProgress()
    @Environment(\.scenePhase) private var phase
    @State private var rendered:UIImage?
    @State private var comparing = false


    private var key:String { PageJob(id:book.id,index:index,scale:scale,paint:paint,fast:fast,coreML:paint && coreML,noSAM:paint && !fast && noSAM).key }
    @State private var image: UIImage?
    var body: some View {
        Group {
            if book.missing?.contains(index) == true {
                Color.secondary.opacity(0.10).frame(height:cover ? 100 : 180)
                    .overlay {
                        if cover { Image(systemName:"arrow.down.circle") }
                        else { Label("第 \(index+1) 个位置未下载，请返回详情页点「补下载」",systemImage:"arrow.down.circle").font(.footnote).padding() }
                    }
            } else if cover, let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let image {
                Image(uiImage:comparing ? image : (rendered ?? image)).resizable()
                    .aspectRatio(image.size.width/image.size.height,contentMode:.fit)
                    .onLongPressGesture(minimumDuration:0.25,maximumDistance:12,perform:{},onPressingChanged:{ down in
                        if rendered != nil { comparing = down }
                    })
                    .overlay {
                        if active,!comparing,let output=info.output,output.0==key,
                           rendered === output.1,!info.displayed {
                            let stamp=info.token
                            PageFrameProbe { [weak info] time in
                                info?.presented(time,stamp,index)
                            }.id(stamp).frame(maxWidth:.infinity,maxHeight:.infinity).allowsHitTesting(false)
                        }
                        if comparing { Text("原图").padding(10).background(.regularMaterial,in:Capsule()) }
                    }
                    .onChange(of:key) { _ in
                        comparing=false
                        rendered=info.output?.0 == key ? info.output?.1 : nil
                    }
                    .onReceive(info.$output) { item in
                        if let item,item.0 == key {rendered=item.1}
                    }
            }
            else { Color.secondary.opacity(0.08).aspectRatio(0.72,contentMode:.fit).overlay(ProgressView()) }
        }.task(id:book.id) {
            let path = book.page(index)
            let size = cover ? 420 : 2950
            let isCover = cover
            let cacheKey = path.path as NSString
            if isCover, let cached = CoverCache.images.object(forKey:cacheKey) {
                image = cached
                return
            }
            let timed = await Task.detached(priority:.userInitiated) { () -> (UIImage?,Double) in
                let begin=PageTiming.now
                let params = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                              kCGImageSourceCreateThumbnailWithTransform:true,
                              kCGImageSourceThumbnailMaxPixelSize:size] as CFDictionary
                guard let s = CGImageSourceCreateWithURL(path as CFURL,nil),
                      let img = CGImageSourceCreateThumbnailAtIndex(s,0,params) else { return (nil,PageTiming.now-begin) }
                let decoded = UIImage(cgImage:img)
                if isCover { CoverCache.images.setObject(decoded,forKey:cacheKey,cost:img.bytesPerRow*img.height) }
                return (decoded,PageTiming.now-begin)
            }.value
            if !Task.isCancelled { image = timed.0 }
            if !cover {
                await info.queue.displayLog("readerDecode p=\(index+1) readerDecodeMs=\(PageTiming.ms(timed.1)) ok=\(timed.0 != nil) cancelled=\(Task.isCancelled)")
            }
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
    var initialPage: Int? = nil
    @AppStorage("night") var night = false
    @Environment(\.scenePhase) private var phase
    @State private var current = 0
    @StateObject private var info = RenderProgress()
    @AppStorage("colorML170") private var coreML=false
    @AppStorage("quickAI") private var fast = true
    @State private var noSAM=false
    @State private var tools = false
    @State private var translating = false
    @AppStorage("readerScale") private var scale = 1
    @AppStorage("readerColor") private var paint = false
    @State private var clean = false
    @State private var restored = false
    @Environment(\.dismiss) var dismiss
    private var job:PageJob? {
        guard restored,phase == .active,!tools,!translating,(paint || scale>1),current>=0,current<book.count else {return nil}
        return PageJob(id:book.id,index:current,scale:scale,paint:paint,fast:fast,coreML:paint && coreML,noSAM:paint && !fast && noSAM)
    }
    @MainActor private func schedule(_ next:PageJob?) {
        if let next {info.measure(next.index)} else {info.turn=nil}
        info.revision+=1
        let revision=info.revision
        let queue=info.queue
        let b=book
        info.reset()
        info.summary=""
        info.output=nil
        if let next { _=info.begin(next.index) }
        let token=info.token
        let state=info
        Task {
            await queue.focus(b,next,revision:revision) { [weak state] event in
                guard let state, state.token == token,let next else {return}
                switch event {
                case .ready(let image,let detail,let attempt):
                    state.attempt=attempt
                    state.output=(next.key,image)
                    state.busy=false
                    state.text="第 \(next.index+1) 页 · 耗时 ms\n"+detail
                case .failed(let message):
                    state.busy=false
                    state.text=message
                case .progress(let message,let value):
                    if state.busy {state.text=message; state.value=value}
                case .ahead(let text): state.summary=text
                }
            }
        }
    }
    var body: some View {
        ScrollViewReader { proxy in
            ZStack {
                ScrollView {
                    LazyVStack(spacing:0) {
                        ForEach(0..<book.count,id:\.self) { i in
                            PageView(book:book,index:i,scale:scale,paint:paint,active:current == i && !tools && !translating,fast:fast,coreML:coreML,noSAM:noSAM,info:info)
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
                    guard current != i else { return }
                    info.markTurn(i)
                    current = i
                    UserDefaults.standard.set(i,forKey:book.key)
                }.onAppear {
                    guard !restored else { return }
                    let n = max(0, min(book.count - 1, initialPage ?? book.readingPage ?? 0))
                    if initialPage != nil { UserDefaults.standard.set(n, forKey: book.key) }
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
                            Button("返回") { dismiss() }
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
                            Button { let target=max(0,current-1); if target != current {info.markTurn(target)}; proxy.scrollTo(target,anchor:.top) } label: { Image(systemName:"chevron.left") }
                            if book.count>1 {
                                Slider(value:Binding(get:{ Double(current) },set:{ n in
                                    if current != Int(n) {info.markTurn(Int(n))}
                                    current = Int(n)
                                    proxy.scrollTo(Int(n),anchor:.top)
                                }),in:0...Double(book.count-1),step:1)
                            }
                            Text("\(current+1)/\(book.count)").font(.caption.monospacedDigit())
                            Button { let target=min(book.count-1,current+1); if target != current {info.markTurn(target)}; proxy.scrollTo(target,anchor:.top) } label: { Image(systemName:"chevron.right") }
                        }.padding().background(.regularMaterial)
                    }
                }
            }
        }.background(night ? Color.black : Color(uiColor:.systemBackground))
        .onChange(of:job) { schedule($0) }
        .onReceive(NotificationCenter.default.publisher(for:ProcessInfo.thermalStateDidChangeNotification)) { _ in schedule(job) }
        .onReceive(NotificationCenter.default.publisher(for:.NSProcessInfoPowerStateDidChange)) { _ in schedule(job) }
        .onDisappear { schedule(nil) }
        .preferredColorScheme(night ? .dark : nil).statusBarHidden(clean)
        .sheet(isPresented:$tools) { ReadingTools(queue:info.queue,pageURL:book.page(current),pageNumber:current+1,scale:$scale,paint:$paint,night:$night,fast:$fast,noSAM:$noSAM).presentationDetents([.fraction(0.80),.large]).presentationDragIndicator(.visible) }
        .sheet(isPresented:$translating) { if #available(iOS 18.0,*) { PageTranslation(url:book.page(current)) } }
    }
}

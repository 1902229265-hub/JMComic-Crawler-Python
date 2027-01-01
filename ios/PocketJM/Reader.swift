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
    var onDecoded: ((Int) -> Void)? = nil
    var leave: (() -> Void)? = nil
    var panelWindow: CGRect? = nil
    @State private var failed = false
    @State private var retry = 0


    private var key:String { PageJob(id:book.id,index:index,scale:scale,paint:paint,fast:fast,coreML:paint && coreML,noSAM:paint && !fast && noSAM).key }
    @State private var image: UIImage?

    @ViewBuilder private func artwork(_ source: UIImage) -> some View {
        let displayed = comparing ? source : (rendered ?? source)
        if let panelWindow {
            PanelArtwork(image: displayed, window: panelWindow)
        } else {
            Image(uiImage: displayed).resizable()
                .aspectRatio(source.size.width/source.size.height,contentMode:.fit)
        }
    }

    private func problem(missing: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: missing ? "arrow.down.circle" : "exclamationmark.triangle").font(.title2)
            Text(missing ? "第 \(index + 1) 页尚未下载" : "第 \(index + 1) 页无法读取")
                .font(.headline).accessibilityIdentifier("reader.error.\(index + 1)")
            if missing && book.pendingCode != nil {
                Text("请返回详情页点「补下载」").font(.footnote)
            }
            HStack(spacing: 18) {
                if !missing {
                    Button("重新加载") { failed = false; retry += 1 }
                        .accessibilityIdentifier("reader.retry.\(index + 1)")
                }
                if let leave { Button("返回详情", action: leave) }
            }.buttonStyle(.bordered)
        }.frame(maxWidth: .infinity, minHeight: 200)
            .background(Color.secondary.opacity(0.08))
    }

    var body: some View {
        VStack(spacing: 0) {
            if book.missing?.contains(index) == true {
                if cover {
                    Color.orange.opacity(0.12).overlay { Image(systemName: "arrow.down.circle") }
                } else {
                    problem(missing: true)
                }
            } else if cover, let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let image {
                artwork(image)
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
            else if failed {
                if cover {
                    Color.secondary.opacity(0.08).overlay { Image(systemName: "photo") }
                } else { problem(missing: false) }
            } else {
                Color.secondary.opacity(0.08).aspectRatio(0.72,contentMode:.fit).overlay(ProgressView())
            }
        }.task(id: "\(book.id)-\(index)-\(retry)") {
            if book.missing?.contains(index) == true {
                onDecoded?(index)
                return
            }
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
            if !Task.isCancelled {
                image = timed.0
                if panelWindow != nil, let item = info.output, item.0 == key { rendered = item.1 }
                failed = timed.0 == nil
                onDecoded?(index)
            }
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
    @AppStorage("experimentalPanelReader23") private var panels = false
    @State private var resumeScroll = false
    @State private var clean = true
    @State private var directory = false
    @State private var openingIndex: Int?
    @State private var restored = false
    @Environment(\.dismiss) var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func closeReader() {
        ReadingMotion.navigate(reduced: reduceMotion) { dismiss() }
    }

    init(book: Book, initialPage: Int? = nil) {
        self.book = book
        self.initialPage = initialPage
        let index = max(0, min(book.count - 1, initialPage ?? book.readingPage ?? 0))
        _current = State(initialValue: index)
        _openingIndex = State(initialValue: index)
    }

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
    private func go(_ index: Int, in proxy: ScrollViewProxy) {
        guard book.count > 0 else { return }
        let target = min(max(0, index), book.count - 1)
        if target != current { info.markTurn(target) }
        if panels {
            current = target
            UserDefaults.standard.set(target, forKey: book.key)
        } else {
            proxy.scrollTo(target, anchor: .top)
        }
    }

    private func didDecode(_ index: Int) {
        if openingIndex == index {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                openingIndex = nil
            }
        }
    }

    @ViewBuilder private func surface(_ proxy: ScrollViewProxy) -> some View {
        if panels {
            PanelPages(book: book, page: current, scale: scale, paint: paint, fast: fast,
                       coreML: coreML, noSAM: noSAM,
                       active: phase == .active && !tools && !translating && !directory,
                       info: info, decoded: didDecode, leave: closeReader,
                       go: { go($0, in: proxy) }, toggleBars: {
                           withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { clean.toggle() }
                       })
                .brightness(night ? -0.16 : 0)
                .onAppear {
                    if !restored, initialPage != nil { UserDefaults.standard.set(current, forKey: book.key) }
                    restored = true
                    resumeScroll = true
                }
        } else {
            pages(proxy)
        }
    }

    private func pages(_ proxy: ScrollViewProxy) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(0..<book.count, id: \.self) { i in
                    PageView(book: book, index: i, scale: scale, paint: paint,
                             active: current == i && !tools && !translating,
                             fast: fast, coreML: coreML, noSAM: noSAM, info: info,
                             onDecoded: didDecode, leave: closeReader)
                        .background(GeometryReader { g in
                            Color.clear.preference(key: Offsets.self, value: [i: g.frame(in: .named("pages")).minY])
                        }).id(i)
                }
                Color.clear.frame(height: 180)
            }
        }
        .coordinateSpace(name: "pages")
        .accessibilityIdentifier("reader.pages")
        .brightness(night ? -0.16 : 0)
        .onTapGesture {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { clean.toggle() }
        }
        .onPreferenceChange(Offsets.self) { offsets in
            guard !panels, !resumeScroll, restored, openingIndex == nil,
                  let i = offsets.filter({ $0.value < 115 }).keys.max(), current != i else { return }
            info.markTurn(i)
            current = i
            UserDefaults.standard.set(i, forKey: book.key)
        }
        .onAppear {
            guard !restored || resumeScroll else { return }
            let n = current
            if initialPage != nil { UserDefaults.standard.set(n, forKey: book.key) }
            DispatchQueue.main.async {
                guard !panels else { return }
                proxy.scrollTo(n, anchor: .top)
                resumeScroll = false
                restored = true
            }
        }
    }

    private func controls(_ proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 0) {
            if !clean {
                ReaderTopBar(title: book.title, back: closeReader,
                             translate: { translating = true }, settings: { tools = true })
                    .transition(ReadingMotion.bar(.top, reduced: reduceMotion))
            }
            Spacer()
            if !tools && !translating {
                ProgressGlass(info: info, page: current, controlsVisible: !clean) {
                    if info.busy { paint = false; scale = 1 }
                    info.reset()
                }.id(info.token)
            }
            if !clean {
                ReaderBottomBar(current: current, count: book.count,
                                go: { go($0, in: proxy) }, directory: { directory = true },
                                settings: { tools = true })
                    .transition(ReadingMotion.bar(.bottom, reduced: reduceMotion))
            }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack {
                surface(proxy).ignoresSafeArea(.container, edges: .vertical)
                    .accessibilityHidden(openingIndex != nil)
                if openingIndex != nil {
                    ReaderOpening(back: closeReader).transition(.opacity)
                } else {
                    controls(proxy)
                }
            }
            .sheet(isPresented: $directory) {
                ReaderDirectory(book: book, current: current) { go($0, in: proxy) }
                    .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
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

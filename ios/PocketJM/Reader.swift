import SwiftUI
import ImageIO

struct PageView: View {
    let book: Book
    let index: Int
    var cover = false
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image { Image(uiImage:image).resizable().scaledToFit() }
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
        }.onDisappear { image = nil }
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
    @State private var clean = false
    @State private var restored = false
    @Environment(\.dismiss) var dismiss
    var body: some View {
        ScrollViewReader { proxy in
            ZStack {
                ScrollView {
                    LazyVStack(spacing:0) {
                        ForEach(0..<book.count,id:\.self) { i in
                            PageView(book:book,index:i)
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
                            Button { night.toggle() } label: { Image(systemName:night ? "sun.max":"moon") }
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
    }
}

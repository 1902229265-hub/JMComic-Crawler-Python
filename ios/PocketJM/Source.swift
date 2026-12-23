import SwiftUI
import WebKit

struct Browser: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context:Context) -> WKWebView { view }
    func updateUIView(_ uiView:WKWebView, context:Context) {}
}

@MainActor final class Source: NSObject, ObservableObject, WKNavigationDelegate {
    let web: WKWebView
    @Published var status = "请输入有权访问的作品编号"
    @Published var busy = false
    var task: Task<Void,Never>?
    @Published var completedPages = 0
    private var pending: WKNavigation?
    private var ready = false
    private var failure: Error?
    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame:.zero,configuration:config)
        super.init()
        web.navigationDelegate = self
    }
    func webView(_ webView: WKWebView,didFinish navigation: WKNavigation!) { if navigation === pending { ready = true } }
    func webView(_ webView: WKWebView,didFail navigation: WKNavigation!,withError error: Error) { if navigation === pending { failure = error } }
    func webView(_ webView: WKWebView,didFailProvisionalNavigation navigation: WKNavigation!,withError error: Error) { if navigation === pending { failure = error } }
    func webView(_ webView: WKWebView,decidePolicyFor navigationAction: WKNavigationAction,decisionHandler: @escaping (WKNavigationActionPolicy)->Void) {
        let scheme = navigationAction.request.url?.scheme
        decisionHandler(scheme == "https" || scheme == "about" ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView,decidePolicyFor navigationResponse: WKNavigationResponse,decisionHandler: @escaping (WKNavigationResponsePolicy)->Void) {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse {
            if [401,403,429,451].contains(http.statusCode) {
                failure = StopDownload("站点拒绝访问或限制请求（HTTP \(http.statusCode)），请检查权限或稍后再试。")
            } else if http.statusCode >= 400 {
                failure = Issue("页面不可用（HTTP \(http.statusCode)）")
            }
        }
        decisionHandler(.allow)
    }
    func load(_ url:URL) async throws {
        try Task.checkCancellation()
        ready = false
        failure = nil
        pending = web.load(URLRequest(url:url,timeoutInterval:15))
        defer { pending = nil; web.stopLoading() }
        for _ in 0..<85 {
            try await Task.sleep(nanoseconds:200000000)
            if let failure { throw failure }
            if ready {
                guard let end = web.url, Routes.origin(end.absoluteString) != nil,
                      end.path == url.path || end.path.hasPrefix(url.path+"/")
                else { throw Issue("该线路未返回作品页面") }
                return
            }
        }
        throw Issue("页面加载超时，请检查站点地址和网络")
    }
    func text(_ script:String) async throws -> String {
        let value = try await web.evaluateJavaScript(script)
        return value as? String ?? ""
    }
    func fetch(number:String) async throws -> Book {
        guard let code = Routes.validNumber(number) else { throw Issue("请输入 1 至 9 位有效作品编号") }
        completedPages = 0
        let defaults = UserDefaults.standard
        let cached = defaults.string(forKey:Routes.cacheKey).flatMap(Routes.origin)
        if let host = cached {
            do {
                status = "连接上次使用的线路…"
                return try await download(host,code)
            } catch let error as StopDownload { throw error }
            catch {
                try Task.checkCancellation()
                if (error as NSError).domain == NSCocoaErrorDomain { throw error }
                defaults.removeObject(forKey:Routes.cacheKey)
            }
        }
        status = "正在自动查找线路…"
        async let resolved = Routes.lookup(Routes.redirect,parse:false)
        async let published = Routes.lookup(Routes.directory,parse:true)
        let (a,b) = await (resolved,published)
        let hosts = Array(Routes.candidates(cache:nil,resolved:a.first,published:b).filter { $0 != cached }.prefix(5))
        var index = 0
        return try await Routes.attempt(hosts) { host in
            index += 1
            self.completedPages = 0
            self.status = "正在读取作品 · 线路 \(index)/\(hosts.count)"
            do {
                let result = try await self.download(host,code)
                defaults.set(host,forKey:Routes.cacheKey)
                return result
            } catch {
                if index == hosts.count, !(error is StopDownload), !Task.isCancelled {
                    throw Issue("未能完成下载。请检查编号和网络。最后一次提示：\(error.localizedDescription)")
                }
                throw error
            }
        }
    }
    private func download(_ origin:String,_ code:String) async throws -> Book {
        guard var parts = URLComponents(string:origin) else { throw Issue("线路无效") }
        parts.path = "/album/"+code
        parts.query = nil
        parts.fragment = nil
        guard let url = parts.url else { throw Issue("站点地址无效") }
        try await load(url)
        for _ in 0..<12 {
            if try await text("document.querySelector('#book-name') ? 'ok' : ''") == "ok" { break }
            try await Task.sleep(nanoseconds:200000000)
        }
        let title = try await text("document.getElementById('book-name')?.textContent?.trim() || ''")
        let list = try await text(#"""
        (() => {
          const ids = [...document.querySelectorAll('[data-album]')].filter(x=>/第\s*\d+\s*[話话]/.test(x.textContent)).map(x=>x.dataset.album).filter(x=>/^\d+$/.test(x));
          return [...new Set(ids)].join(',');
        })()
        """#)
        var ids = list.split(separator:",").map(String.init)
        guard ids.count <= 2000 else { throw StopDownload("章节数量超过上限") }
        if ids.isEmpty {
            guard !title.isEmpty else { throw Issue("无法识别作品页面，请检查编号、站点和访问权限") }
            ids = [code]
        }
        var b = try Shelf.create(title.isEmpty ? "JM "+code : String(title.prefix(100)))
        var total = 0
        do {
            for (chapter,id) in ids.enumerated() {
                parts.path = "/photo/"+id
                guard let link = parts.url else { throw Issue("章节链接无效") }
                status = "正在打开第 \(chapter+1)/\(ids.count) 章"
                try await load(link)
                for _ in 0..<12 {
                    if try await text("document.querySelector('img[id^=album_photo]') ? 'ok' : ''") == "ok" { break }
                    try await Task.sleep(nanoseconds:200000000)
                }
                let count = try await text(#"""
                (() => {
                  const images = Array.from(document.querySelectorAll('img[id^="album_photo"]'));
                  window.__pocketPages = images;
                  return String(images.length);
                })()
                """#)
                guard let pages = Int(count), pages > 0, pages + b.count <= 2000 else { throw Issue("未找到可保存的图片或超过 2000 页") }
                for i in 0..<pages {
                    try Task.checkCancellation()
                    status = "第 \(chapter+1) 章 · \(i+1) / \(pages) 页"
                    _ = try await text("window.__pocketPages[\(i)].scrollIntoView({block:'center'}); 'ok'")
                    var saved = false
                    for _ in 0..<50 {
                        try await Task.sleep(nanoseconds:300000000)
                        let result = try await text("""
                        (() => {
                          const img = window.__pocketPages[\(i)];
                          const canvas = img.parentElement?.querySelector('canvas');
                          if (canvas && canvas.width>80 && canvas.height>80 && canvas.getClientRects().length) {
                            try {return canvas.toDataURL('image/jpeg',0.95)} catch {return 'unavailable'}
                          }
                          if(!img.complete || img.naturalWidth<80 || !img.getClientRects().length || !img.currentSrc.includes('/media/photos/'))return '';
                          return img.currentSrc;
                        })()
                        """)
                        if result.isEmpty { continue }
                        let bytes: Data
                        if result.hasPrefix("data:image/jpeg;base64,"),let d = Data(base64Encoded:String(result.dropFirst(23))) {
                            bytes = d
                        } else if let src = URL(string:result),src.scheme == "https",src.path.contains("/media/photos/"+id+"/") {
                            var request = URLRequest(url:src,timeoutInterval:40)
                            request.setValue(link.absoluteString,forHTTPHeaderField:"Referer")
                            let (data,response) = try await URLSession.shared.data(for:request)
                            if let response = response as? HTTPURLResponse, [401,403,429,451].contains(response.statusCode) {
                                throw StopDownload("图片访问受限（HTTP \(response.statusCode)），请检查权限或稍后再试。")
                            }
                            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Issue("图片请求失败，请检查访问权限") }
                            bytes = data
                        } else { throw Issue("此页无法直接保存，请改用 ZIP 导入") }
                        total += bytes.count
                        guard total <= 1073741824 else { throw StopDownload("文件超过 1 GB") }
                        try b.validateAndStore(bytes,at:b.count)
                        b.count += 1
                        completedPages = b.count
                        saved = true
                        break
                    }
                    if !saved { throw Issue("第 \(i+1) 页加载超时，未保存不完整的作品") }
                }
            }
            try Task.checkCancellation()
            try Shelf.commit(b)
            return b
        } catch { try? FileManager.default.removeItem(at:b.folder); throw error }
    }
}
struct AddOnline: View {
    @StateObject private var source = Source()
    @FocusState private var editing: Bool
    @State private var code = ""
    @Environment(\.dismiss) private var dismiss
    let completed: (Book)->Void
    var body: some View {
        NavigationStack {
            VStack(alignment:.leading,spacing:14) {
                TextField("作品编号",text:$code).keyboardType(.numberPad).focused($editing).font(.title3.monospacedDigit()).disabled(source.busy)
                Button(source.busy ? "停止下载" : "下载到书架") {
                    if source.busy { source.task?.cancel(); source.web.stopLoading(); return }
                    editing = false
                    source.busy = true
                    source.task = Task { @MainActor in
                        defer { source.busy = false; source.task = nil }
                        do {
                            let b = try await source.fetch(number:code)
                            completed(b)
                            dismiss()
                        } catch { source.status = Task.isCancelled ? "已取消" : error.localizedDescription }
                    }
                }.buttonStyle(.borderedProminent)
                if source.busy {
                    HStack {
                        ProgressView()
                        Text("已保存 \(source.completedPages) 页").monospacedDigit()
                    }
                }
                Text(source.status).font(.callout)
                Text("自动选择线路，下载完成后可离线阅读。请保持应用在前台。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Browser(view:source.web).frame(maxWidth:.infinity,maxHeight:320)
                    .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }.padding().textFieldStyle(.roundedBorder).navigationTitle("编号下载")
            .toolbar { Button("关闭") { dismiss() } }
            .onAppear { editing = true }
            .onDisappear { source.task?.cancel(); source.web.stopLoading() }
        }
    }
}

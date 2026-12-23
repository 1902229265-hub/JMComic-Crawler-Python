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
    private var ready = false
    private var failure: Error?
    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame:.zero,configuration:config)
        super.init()
        web.navigationDelegate = self
    }
    func webView(_ webView: WKWebView,didFinish navigation: WKNavigation!) { ready = true }
    func webView(_ webView: WKWebView,didFail navigation: WKNavigation!,withError error: Error) { failure = error }
    func webView(_ webView: WKWebView,didFailProvisionalNavigation navigation: WKNavigation!,withError error: Error) { failure = error }
    func webView(_ webView: WKWebView,decidePolicyFor navigationAction: WKNavigationAction,decisionHandler: @escaping (WKNavigationActionPolicy)->Void) {
        let scheme = navigationAction.request.url?.scheme
        decisionHandler(scheme == "https" || scheme == "about" ? .allow : .cancel)
    }
    func load(_ url:URL) async throws {
        try Task.checkCancellation()
        ready = false
        failure = nil
        web.load(URLRequest(url:url,timeoutInterval:30))
        for _ in 0..<200 {
            try await Task.sleep(nanoseconds:200000000)
            if let failure { throw failure }
            if ready { return }
        }
        throw Issue("页面加载超时，请检查站点地址和网络")
    }
    func text(_ script:String) async throws -> String {
        let value = try await web.evaluateJavaScript(script)
        return value as? String ?? ""
    }
    func fetch(origin:String,number:String) async throws -> Book {
        let code = number.trimmingCharacters(in:.whitespacesAndNewlines)
        guard code.range(of:"^[1-9][0-9]{0,8}$",options:.regularExpression) != nil else { throw Issue("请输入有效数字编号") }
        guard var parts = URLComponents(string:origin.trimmingCharacters(in:.whitespacesAndNewlines)),
              parts.scheme == "https", parts.host != nil, parts.user == nil, parts.password == nil else {
            throw Issue("请填写可访问的 HTTPS 站点首页地址")
        }
        parts.path = "/album/"+code
        parts.query = nil
        parts.fragment = nil
        guard let url = parts.url else { throw Issue("站点地址无效") }
        status = "读取作品信息…"
        try await load(url)
        let title = try await text("document.getElementById('book-name')?.textContent?.trim() || ''")
        let list = try await text(#"""
        (() => {
          const ids = [...document.querySelectorAll('[data-album]')].filter(x=>/第\s*\d+\s*[話话]/.test(x.textContent)).map(x=>x.dataset.album).filter(x=>/^\d+$/.test(x));
          return [...new Set(ids)].join(',');
        })()
        """#)
        var ids = list.split(separator:",").map(String.init)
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
                            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Issue("图片请求失败，请检查访问权限") }
                            bytes = data
                        } else { throw Issue("此页无法直接保存，请改用 ZIP 导入") }
                        total += bytes.count
                        guard total <= 1073741824 else { throw Issue("文件超过 1 GB") }
                        try b.validateAndStore(bytes,at:b.count)
                        b.count += 1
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
    @AppStorage("site") private var site = ""
    @State private var code = ""
    @Environment(\.dismiss) private var dismiss
    let completed: (Book)->Void
    var body: some View {
        NavigationStack {
            VStack(alignment:.leading,spacing:14) {
                TextField("站点首页 https://…",text:$site).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(source.busy)
                TextField("作品编号",text:$code).keyboardType(.numberPad).disabled(source.busy)
                Button(source.busy ? "停止下载" : "下载到书架") {
                    if source.busy { source.task?.cancel(); source.web.stopLoading(); return }
                    source.busy = true
                    source.task = Task { @MainActor in
                        defer { source.busy = false; source.task = nil }
                        do {
                            let b = try await source.fetch(origin:site,number:code)
                            completed(b)
                            dismiss()
                        } catch { source.status = Task.isCancelled ? "已取消" : error.localizedDescription }
                    }
                }.buttonStyle(.borderedProminent)
                Text(source.status).font(.callout)
                Text("只保存你有权下载的内容。请在前台完成下载。站点需支持 /album/ 和 /photo/ 页面。").font(.caption).foregroundStyle(.secondary)
                Browser(view:source.web).allowsHitTesting(false)
            }.padding().textFieldStyle(.roundedBorder).navigationTitle("编号下载")
            .toolbar { Button("关闭") { dismiss() } }
            .onDisappear { source.task?.cancel(); source.web.stopLoading() }
        }
    }
}

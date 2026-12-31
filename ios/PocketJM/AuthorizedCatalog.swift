import SwiftUI
import Foundation

// User-supplied, authorized HTTPS catalog or archive. No downloaded scripts,
// cookies, automatic credential forwarding, or proprietary site scraping.
private struct OPDSLink: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let href: String
    let type: String
    let rel: [String]
    var acquisition: Bool {
        rel.contains { $0.hasPrefix("http://opds-spec.org/acquisition") } &&
        (type.contains("comicbook+zip") || type.contains("application/zip") ||
         URLComponents(string:href)?.path.lowercased().hasSuffix(".cbz") == true ||
         URLComponents(string:href)?.path.lowercased().hasSuffix(".zip") == true)
    }
    var catalog: Bool {
        type.contains("opds") || type.contains("atom+xml")
    }
}
private struct OPDSFeed: Sendable {
    var entries: [OPDSLink] = []
    var search: OPDSLink?
}
private final class AtomCatalogParser: NSObject, XMLParserDelegate {
    var feed = OPDSFeed()
    private var depth = 0
    private var entryDepth: Int?
    private var titleDepth: Int?
    private var title = ""
    private var links: [OPDSLink] = []
    private var invalid = false
    func parse(_ data: Data) throws -> OPDSFeed {
        guard let xml = String(data:data,encoding:.utf8), !xml.uppercased().contains("<!DOCTYPE") else { throw Issue("不支持含 DTD 或非 UTF-8 的目录") }
        let parser = XMLParser(data:data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), !invalid else { throw Issue("无法解析 OPDS Atom 目录") }
        return feed
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String : String]) {
        depth += 1
        guard depth <= 32 else { invalid = true; parser.abortParsing(); return }
        if elementName == "entry", entryDepth == nil {
            entryDepth = depth; title = ""; links = []
        } else if elementName == "title", let entryDepth, depth == entryDepth+1 {
            titleDepth = depth
        } else if elementName == "link", let href = attributeDict["href"], href.count <= 4096 {
            let link = OPDSLink(title: attributeDict["title"] ?? "",href:href,
                                type:attributeDict["type"] ?? "",rel:[attributeDict["rel"] ?? ""])
            if entryDepth != nil { if links.count < 30 { links.append(link) } }
            else if link.rel.contains("search") { feed.search = link }
            else if link.rel.contains("next") && feed.entries.count < 200 { feed.entries.append(.init(title:"下一页",href:link.href,type:link.type,rel:link.rel)) }
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if titleDepth != nil, title.count < 300 { title += String(string.prefix(300-title.count)) }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if titleDepth == depth { titleDepth = nil }
        if entryDepth == depth {
            let name = title.trimmingCharacters(in:.whitespacesAndNewlines)
            if let link = links.first(where: { $0.acquisition }) ?? links.first(where: { $0.catalog }), feed.entries.count < 200 {
                feed.entries.append(.init(title:name.isEmpty ? "未命名" : name,href:link.href,type:link.type,rel:link.rel))
            }
            entryDepth = nil
        }
        depth -= 1
    }
}
private final class OpenSearchParser: NSObject, XMLParserDelegate {
    var template: String?
    func parse(_ data: Data) throws -> String {
        guard let xml = String(data:data,encoding:.utf8), !xml.uppercased().contains("<!DOCTYPE") else { throw Issue("不支持含 DTD 或非 UTF-8 的搜索描述") }
        let parser = XMLParser(data:data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), let template else { throw Issue("目录未提供可用的 OpenSearch 模板") }
        return template
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String:String]) {
        if elementName == "Url", template == nil, let type = attributeDict["type"],
           (type.contains("atom+xml") || type.contains("opds+json")),
           let value = attributeDict["template"], value.count <= 4096 { template = value }
    }
}
private struct AuthorizedOPDS {
    let origin: URL
    let authorization: String?
    private final class TransferGuard: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let limit: Int64
        init(limit: Int64) { self.limit = limit }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
        }
    }
    static func validated(_ value: String) throws -> URL {
        guard value.count <= 4096, !value.contains(where: { $0.isNewline }), let url = URL(string:value.trimmingCharacters(in:.whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil, url.fragment == nil else { throw Issue("请输入无内嵌账号密码的 HTTPS 地址") }
        return url
    }
    func resolve(_ link: String, relativeTo base: URL) throws -> URL {
        guard let url = URL(string:link,relativeTo:base)?.absoluteURL else { throw Issue("目录链接无效") }
        let checked = try Self.validated(url.absoluteString)
        guard checked.host?.lowercased() == origin.host?.lowercased(),
              (checked.port ?? 443) == (origin.port ?? 443) else { throw Issue("跨站链接已阻止，请单独确认并输入授权地址") }
        return checked
    }
    private func transfer(_ url:URL, limit:Int64) async throws -> URL {
        let checked = try resolve(url.absoluteString,relativeTo:origin)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.httpCookieStorage = nil
        config.urlCredentialStorage = nil; config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        var request = URLRequest(url:checked)
        if let authorization { request.setValue(authorization,forHTTPHeaderField:"Authorization") }
        let guardDelegate = TransferGuard(limit:limit)
        let session = URLSession(configuration:config,delegate:guardDelegate,delegateQueue:nil)
        defer { session.finishTasksAndInvalidate() }
        let (temporary,response) = try await session.download(for:request)
        defer { try? FileManager.default.removeItem(at:temporary) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Issue("目录或文件请求失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）")
        }
        let size = Int64(try temporary.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0)
        guard size > 0, size <= limit else { throw Issue("文件大小超过允许范围") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        let name = String(checked.lastPathComponent.prefix(180)).replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"\\",with:"_")
        let local = folder.appendingPathComponent(name.isEmpty || name == "." || name == ".." ? "download" : name)
        do { try FileManager.default.moveItem(at:temporary,to:local) }
        catch { try? FileManager.default.removeItem(at:folder); throw error }
        return local
    }
    static func parseJSON(_ data:Data) throws -> OPDSFeed {
        guard let json = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              json["publications"] is [[String:Any]] || json["navigation"] is [[String:Any]] || json["groups"] is [[String:Any]] else { throw Issue("无效 OPDS JSON") }
        func link(_ object:[String:Any], name:String = "") -> OPDSLink? {
            guard let href = object["href"] as? String, href.count <= 4096 else { return nil }
            let relations = (object["rel"] as? [String]) ?? (object["rel"] as? String).map{[$0]} ?? []
            return OPDSLink(title:String((name.isEmpty ? ((object["title"] as? String) ?? "") : name).prefix(300)),
                            href:href,type:(object["type"] as? String) ?? "",rel:relations)
        }
        var result = OPDSFeed()
        for obj in (json["links"] as? [[String:Any]] ?? []).prefix(100) {
            if let item = link(obj) {
                if item.rel.contains("search") { result.search = item }
                if item.rel.contains("next") { result.entries.append(.init(title:"下一页",href:item.href,type:item.type,rel:item.rel)) }
            }
        }
        func add(_ group:[String:Any]) {
            for obj in (group["navigation"] as? [[String:Any]] ?? []).prefix(200) {
                if let item = link(obj),item.catalog, result.entries.count < 200 { result.entries.append(item) }
            }
            for pub in (group["publications"] as? [[String:Any]] ?? []).prefix(200) {
                let meta = pub["metadata"] as? [String:Any] ?? [:]
                let localized = meta["title"] as? [String:String]
                let name = (meta["title"] as? String) ?? localized?["zh"] ?? localized?["zh-Hans"] ?? localized?["zh-Hant"] ?? localized?["en"] ?? "未命名"
                if let item = (pub["links"] as? [[String:Any]] ?? []).prefix(50).compactMap({link($0,name:name)}).first(where:{$0.acquisition}),
                   result.entries.count < 200 { result.entries.append(item) }
            }
        }
        add(json)
        for group in (json["groups"] as? [[String:Any]] ?? []).prefix(20) { add(group) }
        return result
    }
    func browse(_ url:URL) async throws -> OPDSFeed {
        let file = try await transfer(url,limit:2*1024*1024)
        defer { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
        let data = try Data(contentsOf:file)
        if data.first(where:{ ![9,10,13,32].contains($0) }) == 123 { return try Self.parseJSON(data) }
        return try AtomCatalogParser().parse(data)
    }
    func download(_ url:URL, title:String? = nil) async throws -> Book {
        let file = try await transfer(url,limit:Int64(Shelf.maxTotal))
        defer { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
        try Task.checkCancellation()
        let work = Task.detached { try Shelf.importFile(file,title:title) }
        return try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
    }
    func searchURL(_ link: OPDSLink, keyword:String, base:URL) async throws -> URL {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn:"&=+?#%")
        guard let encoded = keyword.addingPercentEncoding(withAllowedCharacters:allowed) else { throw Issue("搜索词无效") }
        var template = link.href
        var templateBase = base
        if link.type.contains("opensearchdescription+xml") {
            templateBase = try resolve(link.href,relativeTo:base)
            let file = try await transfer(templateBase,limit:128*1024)
            defer { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
            template = try OpenSearchParser().parse(Data(contentsOf:file))
        }
        let original = template
        if let pattern = template.range(of:#"\{[?&]query(?:,[A-Za-z0-9_]+)+\}"#,options:.regularExpression) {
            let separator = template[pattern].dropFirst().first == "&" ? "&" : "?"
            template.replaceSubrange(pattern,with:separator+"query="+encoded)
        }
        template = template.replacingOccurrences(of:"{?query}",with:"?query="+encoded)
            .replacingOccurrences(of:"{&query}",with:"&query="+encoded)
            .replacingOccurrences(of:"{query}",with:encoded)
            .replacingOccurrences(of:"{searchTerms}",with:encoded)
        guard template != original, !template.contains("{") else { throw Issue("此目录没有受支持的服务器搜索模板，可浏览并筛选当前目录") }
        return try resolve(template,relativeTo:templateBase)
    }
}

struct AuthorizedCatalogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var user = ""
    @State private var password = ""
    @State private var keyword = ""
    @State private var current: URL?
    @State private var root: URL?
    @State private var feed = OPDSFeed()
    @State private var status = ""
    @State private var task: Task<Void,Never>?
    @State private var authorized = false
    private func adapter(_ origin:URL) -> AuthorizedOPDS {
        let auth = user.isEmpty ? nil : "Basic "+Data((user+":"+password).utf8).base64EncodedString()
        return AuthorizedOPDS(origin:origin, authorization:auth)
    }
    private func execute(_ work:@escaping () async throws -> Void) {
        guard task == nil, authorized else { return }
        status = "处理中…"
        task = Task { @MainActor in
            defer { task = nil }
            do { try await work(); if !Task.isCancelled { status = "" } }
            catch { if !Task.isCancelled { status = error.localizedDescription } }
        }
    }
    private func browse(_ url:URL, origin:URL) {
        execute {
            let next = try await adapter(origin).browse(url)
            try Task.checkCancellation()
            root = origin; current = url; feed = next
        }
    }
    private func download(_ url:URL, origin:URL, title:String? = nil) {
        execute {
            _ = try await adapter(origin).download(url,title:title)
            NotificationCenter.default.post(name:.pocketDownloadCommitted,object:nil)
            dismiss()
        }
    }
    var body:some View {
        NavigationStack {
            List {
                Section {
                    Label("只搜索授权目录", systemImage: "magnifyingglass")
                        .font(.headline).accessibilityIdentifier("catalog.scope")
                    Text("连接后可筛选当前目录。目录支持服务器搜索时，可搜索更多条目。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("授权目录或漫画文件") {
                    TextField("HTTPS OPDS / CBZ / ZIP 地址",text:$address).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("账号（可选）",text:$user).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("密码（可选，仅当前会话）",text:$password)
                    Toggle("我有权访问并下载此目录的内容",isOn:$authorized)
                    Button("连接 OPDS 目录") {
                        do { let url = try AuthorizedOPDS.validated(address); browse(url,origin:url) }
                        catch { status = error.localizedDescription }
                    }
                    Button("从链接导入漫画") {
                        do { let url = try AuthorizedOPDS.validated(address); download(url,origin:url) }
                        catch { status = error.localizedDescription }
                    }
                }.disabled(task != nil)
                if let root, let current {
                    Section("搜索或浏览") {
                        TextField("漫画名称",text:$keyword)
                        if let link = feed.search {
                            Button("服务器搜索") {
                                execute {
                                    let transport = adapter(root)
                                    let url = try await transport.searchURL(link,keyword:keyword,base:current)
                                    let next = try await transport.browse(url)
                                    try Task.checkCancellation()
                                    self.current = url; feed = next
                                    // Results have already been filtered by the
                                    // server (aliases and semantic matches too).
                                    keyword = ""
                                }
                            }.disabled(keyword.isEmpty)
                        }
                        Button("返回目录首页") { browse(root,origin:root) }
                        ForEach(feed.entries.filter { keyword.isEmpty || $0.title.localizedCaseInsensitiveContains(keyword) || $0.rel.contains("next") }) { item in
                            Button {
                                do {
                                    let url = try adapter(root).resolve(item.href,relativeTo:current)
                                    if item.acquisition { download(url,origin:root,title:item.title) }
                                    else { browse(url,origin:root) }
                                } catch { status = error.localizedDescription }
                            } label: {
                                Label(item.title,systemImage:item.acquisition ? "arrow.down.circle" : "folder")
                            }
                        }
                    }.disabled(task != nil || !authorized)
                }
                if task != nil { ProgressView() }
                if !status.isEmpty { Text(status).foregroundStyle(.secondary).textSelection(.enabled) }
            }.navigationTitle("授权漫画源")
            .toolbar { Button("关闭") { task?.cancel(); dismiss() } }
            .onChange(of:address) { _ in root = nil; current = nil; feed = OPDSFeed() }
            .onChange(of:user) { _ in root = nil; current = nil; feed = OPDSFeed() }
            .onChange(of:password) { _ in root = nil; current = nil; feed = OPDSFeed() }
            .onDisappear { task?.cancel() }
        }
    }
}

#if targetEnvironment(simulator)
enum AuthorizedCatalogSmoke {
    static func run() async throws {
        let origin = try AuthorizedOPDS.validated("https://example.invalid/opds")
        let transport = AuthorizedOPDS(origin:origin, authorization:nil)
        let json = Data(#"{"links":[{"rel":"search","href":"search{?query,title}","type":"application/opds+json"}],"publications":[{"metadata":{"title":{"zh":"测试漫画"}},"links":[{"rel":["http://opds-spec.org/acquisition"],"href":"/book.cbz","type":"application/vnd.comicbook+zip"}]}]}"#.utf8)
        let feed = try AuthorizedOPDS.parseJSON(json)
        guard feed.entries.count == 1, feed.entries[0].title == "测试漫画", feed.entries[0].acquisition,
              let search = feed.search else { throw Issue("OPDS JSON fixture") }
        let found = try await transport.searchURL(search,keyword:"中文&日文",base:origin)
        guard URLComponents(url:found,resolvingAgainstBaseURL:false)?.queryItems?.first?.value == "中文&日文" else { throw Issue("OPDS query escaping") }
        let atom = Data(#"<feed xmlns="http://www.w3.org/2005/Atom"><entry><title>中文测试</title><link rel="http://opds-spec.org/acquisition" type="application/zip" href="/book.zip"/></entry></feed>"#.utf8)
        let parsed = try AtomCatalogParser().parse(atom)
        guard parsed.entries.count == 1, parsed.entries[0].acquisition else { throw Issue("OPDS Atom fixture") }
        guard (try? transport.resolve("https://other.invalid/file.zip",relativeTo:origin)) == nil,
              (try? transport.resolve("file:///etc/passwd",relativeTo:origin)) == nil else { throw Issue("OPDS unsafe origin accepted") }
    }
}
#endif

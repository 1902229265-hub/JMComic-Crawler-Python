import SwiftUI
import Foundation
import os

enum CatalogSource: String, CaseIterable, Identifiable, Sendable {
    case mangaDex, aniList
    var id: String { rawValue }
    var name: String { self == .mangaDex ? "MangaDex" : "AniList" }
    func validatedID(_ value: String) -> String? {
        if self == .mangaDex { return UUID(uuidString: value)?.uuidString.lowercased() }
        guard let id = Int32(value), id > 0, String(id) == value else { return nil }
        return String(id)
    }
}
struct CatalogRecord: Codable, Sendable {
    let externalID: String
    let title: String
    let subtitle: String
    let summary: String
    let tags: [String]
    let year: Int?
}
struct CatalogItem: Identifiable, Sendable {
    let source: CatalogSource
    let record: CatalogRecord
    var id: String { source.rawValue + ":" + record.externalID }
}

// Swift owns all network requests. A script cannot supply any URL, HTTP method,
// header, operation, or credential. Only two fixed public catalog endpoints.
enum CatalogTransport {
    static let maxBytes = 2_097_152
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    static func request(source: CatalogSource, keyword: String? = nil, id: String? = nil) throws -> URLRequest {
        // Exactly one operation must be supplied.
        guard (keyword != nil) != (id != nil) else { throw Issue("无效查询") }
        if let keyword, !(1...100).contains(keyword.count) { throw Issue("请输入 1 至 100 个字") }
        if let id, source.validatedID(id) == nil { throw Issue("无效作品 ID") }
        var req: URLRequest
        switch source {
        case .mangaDex:
            var components = URLComponents()
            components.scheme = "https"
            components.host = "api.mangadex.org"
            if let id, let clean = source.validatedID(id) {
                components.path = "/manga/" + clean
            } else {
                components.path = "/manga"
                components.queryItems = [
                    URLQueryItem(name:"title", value:keyword),
                    URLQueryItem(name:"limit", value:"15"),
                    URLQueryItem(name:"contentRating[]", value:"safe")
                ]
                components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of:"+", with:"%2B")
            }
            guard let url = components.url else { throw Issue("无效查询") }
            req = URLRequest(url:url)
            req.httpMethod = "GET"
        case .aniList:
            guard let url = URL(string:"https://graphql.anilist.co") else { throw Issue("无效查询") }
            req = URLRequest(url:url)
            req.httpMethod = "POST"
            // Fixed read-only operations, no arbitrary GraphQL query from scripts or input.
            let fields = "id type isAdult title { romaji english native } status genres startDate { year }" + (id == nil ? "" : " description(asHtml:false)")
            let query: String
            let variables: [String: Any]
            if let id, let numeric = Int32(id) {
                query = "query ($id:Int!) { Media(id:$id,type:MANGA,isAdult:false) { \(fields) } }"
                variables = ["id":Int(numeric)]
            } else {
                query = "query ($search:String!) { Page(page:1,perPage:15) { media(search:$search,type:MANGA,isAdult:false) { \(fields) } } }"
                variables = ["search":keyword ?? ""]
            }
            req.httpBody = try JSONSerialization.data(withJSONObject:["query":query,"variables":variables])
            req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        }
        req.timeoutInterval = 12
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.httpShouldHandleCookies = false
        req.setValue("PocketJM/1.7 (public metadata search)",forHTTPHeaderField:"User-Agent")
        req.setValue("application/json",forHTTPHeaderField:"Accept")
        return req
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 15
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
    }()
    static func read(_ req: URLRequest) async throws -> Data {
        let began = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = (ProcessInfo.processInfo.systemUptime-began)*1000
            Logger(subsystem:"app.pocketjm.reader",category:"Performance").info("catalogRequest ms=\(elapsed)")
        }
        let (bytes,response) = try await session.bytes(for:req)
        guard let http = response as? HTTPURLResponse else { throw Issue("来源响应无效") }
        if http.statusCode == 429 { throw Issue("来源请求频率受限，请稍后重试") }
        guard (200...299).contains(http.statusCode) else { throw Issue("来源请求失败（HTTP \(http.statusCode)）") }
        guard http.url?.scheme == "https", http.url?.host == req.url?.host,
              http.expectedContentLength <= Int64(maxBytes) else { throw Issue("来源响应超出允许范围") }
        var data = Data()
        for try await byte in bytes {
            if data.count >= maxBytes { throw Issue("来源返回数据过大") }
            data.append(byte)
            if data.count.isMultiple(of:4096) { try Task.checkCancellation() }
        }
        try Task.checkCancellation()
        return data
    }
}

enum CatalogSearch {
    static func search(_ source: CatalogSource, keyword: String) async throws -> [CatalogItem] {
        let data = try await CatalogTransport.read(CatalogTransport.request(source:source,keyword:keyword))
        let records = try CatalogAdapters.decode([CatalogRecord].self,source:source,detail:false,data:data)
        var ids = Set<String>()
        return records.prefix(15).compactMap { record in
            guard source.validatedID(record.externalID) == record.externalID, ids.insert(record.externalID).inserted else { return nil }
            return CatalogItem(source:source,record:record)
        }
    }
    static func detail(_ entry: CatalogItem) async throws -> CatalogRecord {
        let data = try await CatalogTransport.read(CatalogTransport.request(source:entry.source,id:entry.record.externalID))
        let record = try CatalogAdapters.decode(CatalogRecord.self,source:entry.source,detail:true,data:data)
        guard record.externalID == entry.record.externalID else { throw Issue("来源返回了不同作品") }
        return record
    }
}

private struct CatalogOutcome: Sendable {
    let source: CatalogSource
    let items: [CatalogItem]
    let error: String?
}
@MainActor
final class CatalogSearchModel: ObservableObject {
    @Published var keyword = ""
    @Published var sources = Set(CatalogSource.allCases)
    @Published private(set) var results: [CatalogSource:[CatalogItem]] = [:]
    @Published private(set) var errors: [CatalogSource:String] = [:]
    @Published private(set) var pending = Set<CatalogSource>()
    @Published private(set) var submitted = Set<CatalogSource>()
    private var task: Task<Void,Never>?
    private var token = UUID()
    private var lastSubmission = Date.distantPast
    private let searcher: @Sendable (CatalogSource,String) async throws -> [CatalogItem]

    init(searcher: @escaping @Sendable (CatalogSource,String) async throws -> [CatalogItem] = { source, keyword in
        try await CatalogSearch.search(source,keyword:keyword)
    }) { self.searcher = searcher }

    #if targetEnvironment(simulator)
    func waitForTest() async { await task?.value }
    #endif

    var canSearch: Bool {
        (1...100).contains(keyword.trimmingCharacters(in:.whitespacesAndNewlines).count) && !sources.isEmpty && pending.isEmpty
    }
    func cancel() {
        token = UUID()
        task?.cancel()
        task = nil
        pending.removeAll()
    }
    func start() {
        guard canSearch, Date().timeIntervalSince(lastSubmission) >= 1 else { return }
        cancel()
        lastSubmission = Date()
        let query = keyword.trimmingCharacters(in:.whitespacesAndNewlines)
        let selected = sources
        let current = token
        let searcher = self.searcher
        results = [:]; errors = [:]; submitted = selected; pending = selected
        task = Task {
            await withTaskGroup(of: CatalogOutcome.self) { group in
                for source in selected {
                    group.addTask {
                        do { return CatalogOutcome(source:source,items:try await searcher(source,query),error:nil) }
                        catch { return CatalogOutcome(source:source,items:[],error:error.localizedDescription) }
                    }
                }
                for await outcome in group {
                    guard self.token == current, !Task.isCancelled else { group.cancelAll(); break }
                    self.results[outcome.source] = outcome.items
                    if let error = outcome.error { self.errors[outcome.source] = error }
                    self.pending.remove(outcome.source)
                }
            }
            if self.token == current { self.task = nil; self.pending.removeAll() }
        }
    }
}

struct CatalogSearchView: View {
    @StateObject private var model = CatalogSearchModel()
    @Environment(\.dismiss) private var dismiss
    @State private var detail: CatalogItem?
    @State private var authorizedCatalog = false
    @FocusState private var focused: Bool
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("授权漫画源 / 链接导入") { authorizedCatalog = true }
                } footer: { Text("连接有权访问的 OPDS 目录，或导入获授权的漫画压缩包。") }
                Section {
                    TextField("漫画名称",text:$model.keyword)
                        .focused($focused).submitLabel(.search)
                        .onSubmit { if model.canSearch { focused = false; model.start() } }
                    ForEach(CatalogSource.allCases) { source in
                        Toggle(source.name,isOn:Binding(get:{model.sources.contains(source)},set:{ value in
                            if value { model.sources.insert(source) } else { model.sources.remove(source) }
                        })).disabled(!model.pending.isEmpty)
                    }
                    if model.pending.isEmpty {
                        Button("搜索") { focused = false; model.start() }
                            .disabled(!model.canSearch).frame(maxWidth:.infinity)
                    } else {
                        Button("停止搜索",role:.cancel) { model.cancel() }.frame(maxWidth:.infinity)
                    }
                } footer: {
                    Text("搜索词仅发给选中的公开目录。不登录、不保存搜索历史。MangaDex、AniList 只显示作品资料；授权目录的下载使用上方入口。")
                }
                ForEach(CatalogSource.allCases.filter { model.submitted.contains($0) }) { source in
                    Section(source.name) {
                        if model.pending.contains(source) {
                            ProgressView("正在搜索…")
                        } else if let error = model.errors[source] {
                            Text(verbatim:error).foregroundStyle(.secondary)
                        } else if let items = model.results[source] {
                            if items.isEmpty { Text("没有匹配作品").foregroundStyle(.secondary) }
                            ForEach(items) { item in
                                Button { detail = item } label: {
                                    VStack(alignment:.leading,spacing:5) {
                                        Text(verbatim:item.record.title).foregroundStyle(.primary).font(.headline)
                                        HStack {
                                            if let year = item.record.year { Text(verbatim:String(year)) }
                                            if !item.record.subtitle.isEmpty { Text(verbatim:item.record.subtitle) }
                                        }.font(.caption).foregroundStyle(.secondary)
                                    }.padding(.vertical,4)
                                }
                            }
                        } else { Text("已停止").foregroundStyle(.secondary) }
                    }
                }
            }.navigationTitle("多源搜索")
            .toolbar { Button("关闭") { model.cancel(); dismiss() } }
            .sheet(item:$detail) { CatalogDetailView(item:$0) }
            .sheet(isPresented:$authorizedCatalog) { AuthorizedCatalogView() }
            .onDisappear { model.cancel() }
        }
    }
}
private struct CatalogDetailView: View {
    let item: CatalogItem
    @State private var record: CatalogRecord?
    @State private var error = ""
    @State private var retry = 0
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section(item.source.name) {
                    Text(verbatim:(record ?? item.record).title).font(.title2.bold())
                    Text(verbatim:item.record.externalID).font(.caption.monospaced()).textSelection(.enabled)
                    if let year = (record ?? item.record).year { LabeledContent("年份",value:String(year)) }
                    if !(record ?? item.record).subtitle.isEmpty { LabeledContent("状态",value:(record ?? item.record).subtitle) }
                    if !(record ?? item.record).tags.isEmpty { Text(verbatim:(record ?? item.record).tags.joined(separator:" · ")).font(.caption) }
                }
                if let record {
                    Section("简介") { Text(verbatim:record.summary.isEmpty ? "暂无简介" : record.summary).textSelection(.enabled) }
                } else if !error.isEmpty {
                    Section {
                        Text(verbatim:error).foregroundStyle(.secondary)
                        Button("重试详情") { retry += 1 }
                    }
                } else { ProgressView("正在获取详情…") }
            }.navigationTitle("作品详情")
            .toolbar { Button("关闭") { dismiss() } }
            .task(id:retry) {
                error = ""
                do { record = try await CatalogSearch.detail(item) }
                catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }
    }
}


#if targetEnvironment(simulator)
extension CatalogSearch {
    @MainActor static func smoke() async throws {
        let uuid = "12345678-1234-1234-1234-123456789abc"
        let md = """
        {"result":"ok","data":[{"type":"manga","id":"\(uuid)","attributes":{"contentRating":"safe","title":{"zh":"测试漫画"},"year":2020}}]}
        """
        let al = """
        {"data":{"Page":{"media":[{"id":7,"type":"MANGA","isAdult":false,"title":{"native":"本"},"genres":["Action"]}]}}}
        """
        let a = try CatalogAdapters.decode([CatalogRecord].self,source:.mangaDex,detail:false,data:Data(md.utf8))
        let b = try CatalogAdapters.decode([CatalogRecord].self,source:.aniList,detail:false,data:Data(al.utf8))
        guard a.count == 1, a.first?.title == "测试漫画", b.count == 1, b.first?.externalID == "7" else {
            throw Issue("Catalog JSCore mapping")
        }
        let detail = """
        {"data":{"Media":{"id":7,"type":"MANGA","isAdult":false,"title":{"native":"本"},"description":"<b>Text</b>"}}}
        """
        let record = try CatalogAdapters.decode(CatalogRecord.self,source:.aniList,detail:true,data:Data(detail.utf8))
        guard record.summary == "Text" else { throw Issue("Catalog detail mapping") }
        let query = "test + & / 漫画"
        let request = try CatalogTransport.request(source:.mangaDex,keyword:query)
        guard request.url?.host == "api.mangadex.org", request.httpMethod == "GET",
              request.httpShouldHandleCookies == false,
              URLComponents(url:request.url!,resolvingAgainstBaseURL:false)?.queryItems?.first?.value == query else {
            throw Issue("Catalog fixed GET request")
        }
        let post = try CatalogTransport.request(source:.aniList,keyword:query)
        guard post.url?.host == "graphql.anilist.co", post.httpMethod == "POST", post.value(forHTTPHeaderField:"Authorization") == nil,
              let body = post.httpBody, let obj = try JSONSerialization.jsonObject(with:body) as? [String:Any],
              let vars = obj["variables"] as? [String:String], vars["search"] == query else { throw Issue("Catalog fixed POST request") }
        if (try? CatalogTransport.request(source:.mangaDex,id:"../../account")) != nil { throw Issue("Catalog accepted invalid ID") }
        if (try? CatalogAdapters.decode([CatalogRecord].self,source:.aniList,detail:false,data:Data("{".utf8))) != nil {
            throw Issue("Catalog accepted invalid JSON")
        }
        let model = CatalogSearchModel { source, _ in
            if source == .mangaDex { throw Issue("fixture offline") }
            return b.map { CatalogItem(source:source,record:$0) }
        }
        model.keyword = "fixture"
        model.start()
        await model.waitForTest()
        guard model.errors[.mangaDex] != nil, model.results[.aniList]?.count == 1, model.pending.isEmpty else {
            throw Issue("Catalog source failure isolation")
        }
    }
}
#endif

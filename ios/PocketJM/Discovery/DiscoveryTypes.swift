import Foundation

enum DiscoveryError: LocalizedError, Equatable {
  case permission, login, restricted, invalidRequest, unsupported, expired
  case http(Int)
  case network(Int)
  case timeout, offline, tls, throttle, oversize
  case format, repeated, image
  var errorDescription: String? {
    switch self {
    case .permission: return "仅允许已获站方授权的 HTTPS 目录与封面地址。"
    case .login: return "来源要求登录。本模块不接收账号或 Cookie。"
    case .restricted: return "来源拒绝访问，请确认授权。"
    case .invalidRequest: return "查询参数或页码无效。"
    case .unsupported: return "此来源未提供该能力。"
    case .expired: return "缓存已过期，请联网刷新。"
    case .http(let n): return "来源响应异常（HTTP \(n)）。"
    case .network(let n): return "连接失败（\(n)）。"
    case .timeout: return "请求超时，请稍后重试。"
    case .offline: return "网络已断开，未能更新。"
    case .tls: return "安全连接失败，已停止访问。"
    case .throttle: return "来源限制访问频率，请稍后再试。"
    case .oversize: return "响应大小超过限制。"
    case .format: return "未识别到完整目录，可能遇到验证页或接口变化。"
    case .repeated: return "来源返回了重复页，未推进页码。"
    case .image: return "无法读取封面。"
    }
  }
  var canUseStale: Bool {
    switch self {
    case .offline, .timeout, .network, .throttle, .format: return true
    case .http(let n): return n >= 500
    default: return false
    }
  }
  var retryable: Bool {
    switch self {
    case .timeout, .http(502), .http(503), .http(504),
      .network(NSURLErrorNetworkConnectionLost), .network(NSURLErrorCannotConnectToHost):
      return true
    default: return false
    }
  }
}

enum DiscoveryFeed: Hashable, Sendable {
  enum Period: String, Sendable { case all = "a", week = "w", month = "m" }
  case latest
  case popular(Period)
  case category(String, String?)
  case search(String, tag: Bool)
  case hotTags, issues
  case weekly(String?, String)
  case series(Int)
  case detail(String)
  case categories, random

  var isSearch: Bool {
    if case .search = self { return true }
    return false
  }
  var title: String {
    switch self {
    case .latest: return "最新更新"
    case .popular(let period): return period == .week ? "周榜" : (period == .month ? "月榜" : "人气")
    case .category: return "分类"
    case .search(_, let tag): return tag ? "标签搜索" : "关键词搜索"
    case .hotTags: return "热门标签"
    case .issues: return "每周必看期数"
    case .weekly: return "每周必看"
    case .series(let day): return day == 0 ? "已完结" : "连载更新"
    case .detail: return "详情"
    case .categories: return "分类目录"
    case .random: return "随机推荐"
    }
  }
}

struct DiscoveryItem: Codable, Identifiable, Sendable, Hashable {
  let id: String
  let title: String
  var authors: [String] = []
  var tags: [String] = []
  var category: String?
  var episode: String?
  var pages: Int?
  var published: String?
  var updated: String?
  var thumbnail: URL?
  var preview: URL?
}

struct DiscoveryChoice: Codable, Hashable, Identifiable, Sendable {
  let id: String
  let title: String
  var date: String?
}

struct DiscoveryPage: Codable, Sendable {
  var items: [DiscoveryItem] = []
  var choices: [DiscoveryChoice] = []
  var types: [DiscoveryChoice] = []
  var total: Int?
  var next: Int?
}

// UI owns one cursor per section. A failed append leaves both data and cursor intact.
struct DiscoveryCursor {
  private(set) var value = DiscoveryPage()
  private var seen = Set<String>()
  mutating func apply(_ page: DiscoveryPage, number: Int) throws {
    guard number == 1 || value.next == number,
      page.next == nil || page.next == number + 1
    else { throw DiscoveryError.invalidRequest }
    var ids = number == 1 ? Set<String>() : seen
    let fresh = page.items.filter { ids.insert($0.id).inserted }
    guard number == 1 || !fresh.isEmpty || page.items.isEmpty else { throw DiscoveryError.repeated }
    if number == 1 {
      value = page
      value.items = fresh
    } else {
      value.items.append(contentsOf: fresh)
      value.total = page.total ?? value.total
    }
    seen = ids
    value.next = page.next
  }
}

protocol DiscoverySource: Sendable {
  var namespace: String { get }
  func endpoint(_ feed: DiscoveryFeed, page: Int) throws -> URL
  func parse(_ data: Data, feed: DiscoveryFeed, page: Int) throws -> DiscoveryPage
  func permits(_ url: URL, cover: Bool) -> Bool
}

struct JMWeb: DiscoverySource {
  let root: URL
  let media: URL
  var namespace: String { "jm.web.1|" + root.absoluteString + "|" + media.absoluteString }

  // Authorization is explicitly scoped to two origins. Never discover additional mirrors.
  init(address: String, covers: String, adult: Bool, authorized: Bool) throws {
    func origin(_ address: String) -> URL? {
      let clean = address.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let c = URLComponents(string: clean), let host = c.host?.lowercased(),
        c.scheme == "https", c.user == nil, c.password == nil,
        c.port == nil || c.port == 443, c.query == nil, c.fragment == nil,
        c.path == "" || c.path == "/"
      else { return nil }
      return URL(string: "https://" + host)
    }
    guard adult, authorized, let base = origin(address),
      Routes.origin(base.absoluteString) == base.absoluteString,
      let cdn = covers.isEmpty ? base : origin(covers),
      cdn == base
        || cdn.host?.range(
          of: #"^cdn-msp(?:2|3|12)?\.(?:jmdanjonproxy\.(?:vip|xyz)|jmapiproxy[123]\.cc)$"#,
          options: .regularExpression) != nil
    else { throw DiscoveryError.permission }
    root = base
    media = cdn
  }
  func permits(_ url: URL, cover: Bool) -> Bool {
    guard url.scheme == "https", url.host == (cover ? media.host : root.host),
      url.user == nil, url.password == nil, url.port == nil, url.fragment == nil
    else { return false }
    if cover {
      return url.query == nil
        && url.path.range(
          of: #"^/media/albums/[1-9][0-9]{0,8}(?:_3x4)?\.jpg$"#, options: .regularExpression) != nil
    }
    return url.path.range(
      of:
        #"^/(?:album/[1-9][0-9]{0,8}|albums(?:/[a-zA-Z0-9_-]+(?:/sub/[a-zA-Z0-9_-]+)?)?|search/photos|week(?:/[a-zA-Z0-9_-]+)?|serialization/[0-7])$"#,
      options: .regularExpression) != nil
  }

  func endpoint(_ feed: DiscoveryFeed, page: Int) throws -> URL {
    guard (1...100000).contains(page) else { throw DiscoveryError.invalidRequest }
    var path = "/albums"
    var fields = [("page", String(page)), ("o", "mr"), ("t", "a")]
    func segment(_ text: String) throws -> String {
      guard text.range(of: #"^[a-zA-Z0-9_-]{1,40}$"#, options: .regularExpression) != nil
      else { throw DiscoveryError.invalidRequest }
      return text
    }
    switch feed {
    case .latest: break
    case .popular(let period):
      fields = [("page", String(page)), ("o", "mv"), ("t", period.rawValue)]
    case .category(let category, let sub):
      path += "/" + (try segment(category))
      if let sub { path += "/sub/" + (try segment(sub)) }
    case .search(let text, let tag):
      let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard (1...120).contains(q.count), !q.contains(where: { $0.isNewline }) else {
        throw DiscoveryError.invalidRequest
      }
      if !tag, let id = Routes.validNumber(q) { return try endpoint(.detail(id), page: page) }
      path = "/search/photos"
      fields += [("main_tag", tag ? "3" : "0"), ("search_query", q)]
    case .detail(let id):
      guard Routes.validNumber(id) == id else { throw DiscoveryError.invalidRequest }
      path = "/album/" + id
      fields = []
    case .hotTags: fields = []
    case .issues:
      path = "/week"
      fields = []
    case .weekly(let id, let type):
      path = "/week"
      if let id { path += "/" + (try segment(id)) }
      fields = [("type", try segment(type))]
    case .series(let day):
      guard (0...7).contains(day) else { throw DiscoveryError.invalidRequest }
      path = "/serialization/\(day)"
      fields = []
    case .random, .categories: throw DiscoveryError.unsupported
    }
    guard page == 1 || fields.contains(where: { $0.0 == "page" }),
      var url = URLComponents(url: root, resolvingAgainstBaseURL: false)
    else { throw DiscoveryError.invalidRequest }
    url.path = path
    if !fields.isEmpty {
      url.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
      url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }
    guard let result = url.url else { throw DiscoveryError.invalidRequest }
    return result
  }

  func item(_ id: String, title: String) throws -> DiscoveryItem {
    guard Routes.validNumber(id) == id, !title.isEmpty, title.count <= 1000 else {
      throw DiscoveryError.format
    }
    let base = media.appendingPathComponent("media/albums")
    return DiscoveryItem(
      id: id, title: title, thumbnail: base.appendingPathComponent(id + "_3x4.jpg"),
      preview: base.appendingPathComponent(id + ".jpg"))
  }
}

import Foundation
import SwiftSoup

extension String {
  fileprivate func matchGroup(_ pattern: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern),
      let hit = re.firstMatch(in: self, range: NSRange(startIndex..., in: self)),
      let r = Range(hit.range(at: 1), in: self)
    else { return nil }
    return String(self[r])
  }
  fileprivate var countNumber: Int? { Int(replacingOccurrences(of: ",", with: "")) }
}

extension Element {
  fileprivate func firstText(_ selector: String) throws -> String? {
    let text = try select(selector).first()?.text() ?? ""
    return text.isEmpty ? nil : text
  }
  fileprivate func labels(_ selector: String) throws -> [String] {
    var seen = Set<String>()
    return try select(selector).array().prefix(100).map { try $0.text() }.filter {
      !$0.isEmpty && seen.insert($0).inserted
    }
  }
}

extension JMWeb {
  func parse(_ data: Data, feed: DiscoveryFeed, page: Int) throws -> DiscoveryPage {
    try Task.checkCancellation()
    guard data.count <= 3 * 1024 * 1024, let html = String(data: data, encoding: .utf8) else {
      throw DiscoveryError.format
    }
    do {
      let doc = try SwiftSoup.parse(html)
      if try doc.select("form[action*=login] input[type=password]").size() > 0,
        try doc.select(".list-col, #book-name, .week-time-item, .list-item").isEmpty()
      {
        throw DiscoveryError.login
      }
      try Task.checkCancellation()
      switch feed {
      case .detail(let id): return try album(doc, expected: id)
      case .search(let q, let tag):
        if try !doc.select("fieldset legend + div").isEmpty() {
          throw DiscoveryError.invalidRequest
        }
        if !tag, let id = Routes.validNumber(q) { return try album(doc, expected: id) }
        if try doc.getElementById("book-name") != nil { return try album(doc, expected: nil) }
      case .hotTags:
        let labels = try doc.labels(".tag-hot-main a.tag-block[href^=/search/photos?]")
        guard !labels.isEmpty else { throw DiscoveryError.format }
        var seen = Set<String>()
        return DiscoveryPage(
          choices: labels.filter { seen.insert($0).inserted }.map {
            DiscoveryChoice(id: $0, title: $0)
          })
      case .issues:
        var page = DiscoveryPage()
        for link in try doc.select(".week-time-item a[href]").array() {
          guard let id = try link.attr("href").matchGroup(#"^/week/(\d+)"#),
            let name = try link.firstText(".week-title")
          else { throw DiscoveryError.format }
          page.choices.append(
            DiscoveryChoice(id: id, title: name, date: try link.firstText(".week-time")))
        }
        for link in try doc.select(".nav-pills a[href]").array() {
          guard let id = try link.attr("href").matchGroup(#"^/week(?:/\d+)?\?type=([\w-]+)"#) else {
            continue
          }
          let name = try link.text()
          if !name.isEmpty { page.types.append(DiscoveryChoice(id: id, title: name)) }
        }
        guard !page.choices.isEmpty, !page.types.isEmpty else { throw DiscoveryError.format }
        return page
      case .weekly:
        guard try !doc.select(".week-time-item").isEmpty() else { throw DiscoveryError.format }
        let records = try cards(doc, "div.video-text-block")
        guard !records.isEmpty else { throw DiscoveryError.format }
        return DiscoveryPage(items: records, total: records.count)
      case .series:
        guard
          try !doc.select(
            "li[data-ctype=all], li[data-ctype=hanman], li[data-ctype=nohanman], div.list-item[data-ctype=hanman], div.list-item[data-ctype=nohanman]"
          ).isEmpty()
        else { throw DiscoveryError.format }
        let records = try cards(doc, "div.list-item[data-ctype]")
        return DiscoveryPage(items: records, total: records.count)
      case .categories, .random: throw DiscoveryError.unsupported
      default: break
      }
      return try listing(doc, page)
    } catch let e as DiscoveryError { throw e } catch is CancellationError {
      throw CancellationError()
    } catch { throw DiscoveryError.format }
  }

  private func cards(_ doc: Document, _ selector: String) throws -> [DiscoveryItem] {
    var result = [DiscoveryItem]()
    let nodes = try doc.select(selector).array()
    guard nodes.count <= 500 else { throw DiscoveryError.format }
    for card in nodes {
      try Task.checkCancellation()
      let overlay = try card.select(".thumb-overlay-albums").first() ?? card
      var code: String?
      for link in try overlay.select("a[href]").array() {
        let href = try link.attr("href")
        if let path = URLComponents(string: href)?.path,
          let id = path.matchGroup(#"^/album/([0-9]+)(?:/|$)"#)
        {
          code = id
          break
        }
      }
      guard let id = code else {
        if try card.firstText(".video-title") != nil { throw DiscoveryError.format }
        continue
      }
      let title =
        try card.firstText(".video-title") ?? overlay.select("img[title]").first()?.attr("title")
        ?? ""
      var book = try item(id, title: title)
      book.tags = try card.labels(".tags a")
      book.authors = try card.labels("p.title-truncate a, [data-type=author] a")
      book.category = try card.firstText(".label-category")
      book.episode = try card.firstText(".comic-ep")
      result.append(book)
    }
    return result
  }

  private func listing(_ doc: Document, _ page: Int) throws -> DiscoveryPage {
    let records = try cards(doc, "div.list-col")
    let summary = try doc.firstText(".search-pagination-total") ?? doc.firstText(".well-sm") ?? ""
    let count =
      summary.matchGroup(#"共\s*([\d,]+)\s*部"#)
      ?? summary.matchGroup(#"([\d,]+)\+?\s*(?:A漫|搜[索尋寻][結结]果)"#)
    let total = count?.countNumber
    var next = false
    var active: Int?
    if let value = try doc.firstText(".pagination .active") { active = Int(value) }
    if let active, active != page { throw DiscoveryError.repeated }
    for link in try doc.select(".pagination a[href], a[rel=next]").array() {
      let href = try link.attr("href")
      if let p = URLComponents(string: href)?.queryItems?.first(where: { $0.name == "page" })?
        .value,
        Int(p) == page + 1
      {
        next = true
      }
    }
    if records.isEmpty {
      let legacyEmpty =
        try !doc.select("div.well-sm, div.search-pagination-total").isEmpty()
        && doc.select(".list-col, .alert-danger, form[action*=challenge]").isEmpty()
      guard !next, total == 0 || (total == nil && legacyEmpty) else { throw DiscoveryError.format }
    } else if total == 0 {
      throw DiscoveryError.format
    }
    // Explicit next link wins. Use a known total only if pagination markup is absent.
    if !next, let total, try doc.select(".pagination").isEmpty() {
      next = page * 80 < total
    }
    return DiscoveryPage(items: records, total: total, next: next ? page + 1 : nil)
  }

  private func album(_ doc: Document, expected: String?) throws -> DiscoveryPage {
    guard let id = try doc.firstText("span.number")?.matchGroup(#"JM([0-9]+)"#),
      expected == nil || id == expected, let name = try doc.firstText("#book-name")
    else { throw DiscoveryError.format }
    var book = try item(id, title: name)
    book.authors = try doc.labels("span[data-type=author] a")
    book.tags = try doc.labels("span[data-type=tags] a")
    book.pages = try doc.firstText(".pagecount")?.matchGroup(#"[:：]\s*([0-9,]+)"#)?.countNumber
    for span in try doc.select("span").array() {
      let value = span.ownText()
      if value.hasPrefix("上架日期") { book.published = value.matchGroup(#"[:：]\s*(.+)"#) }
      if value.hasPrefix("更新日期") { book.updated = value.matchGroup(#"[:：]\s*(.+)"#) }
    }
    return DiscoveryPage(items: [book], total: 1)
  }
}

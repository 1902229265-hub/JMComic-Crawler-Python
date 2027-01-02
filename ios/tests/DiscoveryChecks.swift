// Separate harness. Not in the application target. Never makes a JM request.
import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

private func check(_ v: Bool, _ line: Int = #line) throws {
  if !v { throw NSError(domain: "DiscoveryChecks.line", code: line) }
}
private func expect(_ error: DiscoveryError, _ work: () async throws -> Void) async throws {
  do {
    try await work()
    try check(false)
  } catch let problem as DiscoveryError { try check(error == problem) }
}

// Synchronize against observed lifecycle events, independent of runner speed.
// The deadline only bounds a broken test. It never substitutes for a condition.
private func until(_ ready: @Sendable () -> Bool, line: Int = #line) async throws {
  let deadline = DiscoveryStats.now + 20
  while !ready() {
    try check(DiscoveryStats.now < deadline, line)
    try await Task.sleep(nanoseconds: 2_000_000)
  }
}

private actor Script {
  var code = [Int]()
  var calls = 0
  let data: Data
  init(_ data: Data) { self.data = data }
  func reset(_ values: [Int]) { code = values }
  func get() async throws -> (Data, Int, Double?) {
    calls += 1
    try await Task.sleep(nanoseconds: 60_000_000)
    let status = code.isEmpty ? 200 : code.removeFirst()
    if status == 0 { throw URLError(.notConnectedToInternet) }
    if status == -1 { throw URLError(.timedOut) }
    return (data, status, nil)
  }
}

// Independent public API, used only for HTTP/cover integration, never as JM evidence.
private struct ControlCatalog: DiscoverySource {
  let namespace = "public-control-only"
  let site = "www.peppercarrot.com"
  func endpoint(_ feed: DiscoveryFeed, page: Int) throws -> URL {
    URL(string: "https://www.peppercarrot.com/0_sources/episodes.json")!
  }
  func permits(_ url: URL, cover: Bool) -> Bool {
    url.host == site && url.scheme == "https" && url.path.hasPrefix("/0_sources/")
      && (cover
        ? url.path.hasSuffix(".jpg") && !url.lastPathComponent.contains("P0")
        : url.lastPathComponent == "episodes.json")
  }
  struct Episode: Decodable {
    let name: String
    let total_pages: Int
    let translated_languages: [String]
  }
  func parse(_ data: Data, feed: DiscoveryFeed, page: Int) throws -> DiscoveryPage {
    let all = try JSONDecoder().decode([Episode].self, from: data)
    let offset = (page - 1) * 12
    var result = DiscoveryPage(total: all.count, next: offset + 12 < all.count ? page + 1 : nil)
    for ep in all.reversed().dropFirst(offset).prefix(12) {
      let fields = ep.name.split(separator: "_", maxSplits: 1)
      guard fields.count == 2, ep.translated_languages.contains("cn") else {
        throw DiscoveryError.format
      }
      let id = String(fields[0].dropFirst(2))
      func image(_ size: String) -> URL? {
        URL(
          string:
            "https://\(site)/0_sources/\(ep.name)/\(size)/cn_Pepper-and-Carrot_by-David-Revoy_E\(id).jpg"
        )
      }
      result.items.append(
        .init(
          id: id, title: fields[1].replacingOccurrences(of: "-", with: " "),
          pages: ep.total_pages + 1,
          thumbnail: image("low-res"), preview: image("hi-res")))
    }
    return result
  }
}

#if canImport(ImageIO)
  import ImageIO
  import CoreGraphics
#endif

// Same 5 independent requests, same rate limit and 460 ms response time.
// Synthetic waiting only. Network, device and upstream timings are separate.
private func boundedBench(_ jm: JMWeb) async throws {
  for width in 1...3 {
    let stats = DiscoveryStats()
    let transport = DiscoveryHTTP(
      stats: stats, concurrency: width,
      fetch: { _, _ in
        try await Task.sleep(nanoseconds: 460_000_000)
        return (Data([1]), 200, nil)
      })
    let t = DiscoveryStats.now
    try await withThrowingTaskGroup(of: Void.self) { group in
      for n in 1...5 {
        let url = try jm.endpoint(.latest, page: n)
        group.addTask { _ = try await transport.load(url, cover: false, rank: 2) }
      }
      try await group.waitForAll()
    }
    try check(stats.count("page.requests") == 5)
    print(
      "synthetic 5 calls, delay=460ms, interval>=200ms, width", width,
      "elapsed ms", Int((DiscoveryStats.now - t) * 1000))
  }
}

private func exerciseSearch(_ jm: JMWeb, _ tmp: URL, raw: Data) async throws {
  let script = Script(raw)
  let control = DiscoveryStats()
  let service = DiscoveryService(
    source: jm, parent: tmp,
    fetch: { url, _ in
      if url.path == "/albums", url.query?.contains("o=mr") == true {
        control.add("started")
        try await until { Task.isCancelled }
        try Task.checkCancellation()
      }
      return try await script.get()
    })
  var t: Task<DiscoveryPage, Error>?
  for n in 1...18 {
    t?.cancel()
    t = Task {
      try await DiscoveryService.debounceSearch()
      return try await service.refresh(.search("sample\(n)", tag: false))
    }
    await Task.yield()
  }
  let last = try await t?.value
  try check(last?.items.count == 2)
  try check(await script.calls == 1)
  try check(await service.cached(.search("sample18", tag: false)) == nil)
  let task = Task { try await service.refresh(.latest) }
  try await until { control.count("started") == 1 }
  task.cancel()
  do {
    _ = try await task.value
    try check(false)
  } catch is CancellationError {}
  let next = try await service.refresh(.popular(.week))
  try check(next.items.count == 2)
  print("PASS 18 quick changes, one final search, no search cache, cancellation and section switch")
  let mixed = DiscoveryService(
    source: jm, parent: tmp,
    fetch: { url, _ in
      if url.query?.contains("t=w") == true { return (Data(), 401, nil) }
      return (raw, 200, nil)
    })
  async let ok = mixed.refresh(.latest)
  try await expect(.login) { _ = try await mixed.refresh(.popular(.week)) }
  let peer = try await ok
  try check(peer.items.count == 2)
  let tls = DiscoveryService(
    source: jm, parent: tmp, fetch: { _, _ in throw URLError(.serverCertificateUntrusted) })
  try await expect(.tls) { _ = try await tls.refresh(.popular(.month)) }
  try check(tls.stats.count("page.requests") == 1)
  let damaged = DiscoveryService(source: jm, parent: tmp, fetch: { _, _ in (raw, 200, nil) })
  try await expect(.image) { _ = try await damaged.coverData(peer.items[0].thumbnail!) }
  try check(!jm.permits(URL(string: "https://jmtest.cc/photo/73")!, cover: false))
  try check(!jm.permits(URL(string: "https://jmtest.cc/media/photos/1/1.jpg")!, cover: true))
  print("PASS isolated 401, TLS stop, malformed cover, body URL rejected")
}

#if canImport(ImageIO)
  private func exerciseImages(_ jm: JMWeb, _ parent: URL) async throws {
    guard
      let ctx = CGContext(
        data: nil, width: 1200, height: 1600, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw DiscoveryError.image }
    let encoded = NSMutableData()
    guard let original = ctx.makeImage(),
      let sink = CGImageDestinationCreateWithData(
        encoded as CFMutableData, "public.jpeg" as CFString, 1, nil)
    else { throw DiscoveryError.image }
    CGImageDestinationAddImage(sink, original, nil)
    try check(CGImageDestinationFinalize(sink))
    let jpeg = encoded as Data
    let service = DiscoveryService(
      source: jm, parent: parent.appendingPathComponent("pixels"),
      fetch: { _, _ in (jpeg, 200, nil) })
    let first = try jm.item("1", title: "fixture")
    let initial = first.thumbnail!
    async let one = service.pixels.load(initial, large: false, service: service)
    async let two = service.pixels.load(initial, large: false, service: service)
    let pair = try await (one, two)
    try check(pair.0.image.height == 360 && pair.1.image.height == 360)
    try check(service.stats.count("cover.requests") == 1)
    _ = try await service.pixels.load(initial, large: false, service: service)
    try check(service.stats.count("cover.decodedHit") >= 1)
    let preview = try await service.pixels.load(first.preview!, large: true, service: service)
    try check(preview.image.height == 1600 && service.stats.count("cover.requests") == 2)
    let epoch = await service.store.epoch()
    var urls = [URL]()
    for n in 2...241 {
      let u = try jm.item(String(n), title: "fixture").thumbnail!
      urls.append(u)
      await service.store.save(
        jpeg, key: jm.namespace + "|" + u.absoluteString, cover: true, epoch: epoch)
    }
    await service.pressure()
    let start = DiscoveryStats.now
    for offset in stride(from: 0, to: 240, by: 8) {
      try await withThrowingTaskGroup(of: Int.self) { group in
        for url in urls[offset..<(offset + 8)] {
          group.addTask {
            let image = try await service.pixels.load(url, large: false, service: service)
            return image.image.height
          }
        }
        for try await height in group { try check(height == 360) }
      }
      if (offset + 8) % 40 == 0 {
        print(
          "Apple fixture images", offset + 8,
          service.stats.report().components(separatedBy: "\n")[0])
      }
    }
    service.stats.time("240.cachedImages", since: start)
    await service.pressure()
    _ = try await service.pixels.load(initial, large: false, service: service)
    try check(service.stats.count("cover.requests") == 2)
    try check(service.stats.count("cover.disk") >= 241)
    print(
      "PASS Apple ImageIO, 240 distinct keys, synthetic JPEG 1200x1600, uncropped preview, pressure recovery",
      service.stats.report())
    try await service.clear()
  }
#endif

private func exerciseShiftingPages(_ jm: JMWeb, _ dir: URL) async throws {
  let source = DiscoveryService(source: jm, parent: dir.appendingPathComponent("shift")) { url, _ in
    guard
      let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first(where: { $0.name == "page" })?.value, let page = Int(raw),
      (1...3).contains(page)
    else { throw DiscoveryError.invalidRequest }
    var body = ""
    for id in ((page - 1) * 80 + 1)...(page * 80) {
      body += "<div class='list-col'><a href='/album/\(id)'><img title='Card \(id)'></a></div>"
    }
    return (Data((body + "<div class='search-pagination-total'>共 240 部</div>").utf8), 200, nil)
  }
  var cursor = DiscoveryCursor()
  let first = try await source.refresh(.latest)
  try cursor.apply(first, number: 1)
  try check(await source.initialSnapshot(.latest, page: 1)?.items == first.items)
  // Seed a duplicate old page 2. A stale preview used to throw before the online request.
  let stale = DiscoveryPage(items: first.items, total: 240, next: 3)
  let key = jm.namespace + "|" + String(describing: DiscoveryFeed.latest) + "|2"
  await source.store.save(
    try JSONEncoder().encode(stale), key: key, cover: false,
    epoch: await source.store.epoch())
  try check(await source.cached(.latest, page: 2)?.items == first.items)
  try await expect(.repeated) { try cursor.apply(stale, number: 2) }
  try check(cursor.value.next == 2)
  for n in 2...3 {
    try check(await source.initialSnapshot(.latest, page: n) == nil)
    let next = try await source.refresh(.latest, page: n)
    try cursor.apply(next, number: n)
  }
  try check(cursor.value.items.map(\.id) == (1...240).map { String($0) })
  try check(cursor.value.next == nil && source.stats.count("page.requests") == 3)
  try check(source.stats.count("cover.requests") == 0)
  print("PASS stale second page did not block online refresh, 240 ordered entries, 3 calls")
}

@main struct DiscoveryChecks {
  static func main() async {
    setbuf(stdout, nil)
    do { try await run() } catch {
      print("DiscoveryChecks failed", error)
      exit(1)
    }
  }
  static func run() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    if CommandLine.arguments.contains("live") || CommandLine.arguments.contains("replay") {
      let s: DiscoveryService
      if CommandLine.arguments.contains("replay") {
        print("OFFLINE replay of separately retrieved public responses")
        let path = URL(fileURLWithPath: CommandLine.arguments.last!, isDirectory: true)
        s = DiscoveryService(
          source: ControlCatalog(), parent: tmp,
          fetch: { url, _ in
            let name =
              url.lastPathComponent.hasSuffix(".json")
              ? "ep.json" : url.deletingLastPathComponent().lastPathComponent + ".jpg"
            return (try Data(contentsOf: path.appendingPathComponent(name)), 200, nil)
          })
      } else {
        s = DiscoveryService(source: ControlCatalog(), parent: tmp)
      }
      let start = DiscoveryStats.now
      let first = try await s.refresh(.latest)
      s.stats.time("cold", since: start)
      guard let item = first.items.first, let small = item.thumbnail, let large = item.preview
      else { throw DiscoveryError.format }
      print(
        "PUBLIC CONTROL ONLY (not JM)", first.total ?? 0, item.id, item.title, first.items.count)
      let cold = try await s.coverData(small)
      let hd = try await s.coverData(large, rank: 5)
      try check(cold.count > 1000 && hd.count > cold.count)
      print("HTTP bytes", cold.count, hd.count)
      #if canImport(ImageIO)
        let thumbnail = try await s.pixels.load(small, large: false, service: s)
        let preview = try await s.pixels.load(large, large: true, service: s)
        try check(thumbnail.image.width <= 360 && preview.image.width > thumbnail.image.width)
        print("Verified Apple cover widths", thumbnail.image.width, preview.image.width)
      #endif
      let offline = DiscoveryService(
        source: ControlCatalog(), parent: tmp,
        fetch: { _, _ in throw URLError(.notConnectedToInternet) })
      let warm = DiscoveryStats.now
      let cached = await offline.cached(.latest)
      offline.stats.time("warmDisk", since: warm)
      try check(cached?.items.first?.id == item.id)
      try check(try await offline.coverData(small) == cold)
      try check(offline.stats.count("cover.requests") == 0)
      print(s.stats.report(), offline.stats.report(), separator: "\n")
      return
    }
    let jm = try JMWeb(address: "https://jmtest.cc", covers: "", adult: true, authorized: true)
    try await expect(.permission) {
      _ = try JMWeb(address: "https://jmtest.cc", covers: "", adult: false, authorized: true)
    }
    try await expect(.permission) {
      _ = try JMWeb(address: "https://jmtest.cc", covers: "", adult: true, authorized: false)
    }
    try await expect(.permission) {
      _ = try JMWeb(
        address: "https://jmtest.cc@other.invalid", covers: "", adult: true, authorized: true)
    }
    try await expect(.permission) {
      _ = try JMWeb(
        address: "https://jmtest.cc", covers: "https://other.invalid", adult: true, authorized: true
      )
    }
    for f in [DiscoveryFeed.categories, .random] {
      try await expect(.unsupported) { _ = try jm.endpoint(f, page: 1) }
    }
    for p in [0, -1, 100001] {
      try await expect(.invalidRequest) { _ = try jm.endpoint(.latest, page: p) }
    }
    for (f, suffix) in [
      (DiscoveryFeed.latest, "/albums?page=1&o=mr&t=a"),
      (.popular(.all), "/albums?page=1&o=mv&t=a"),
      (.popular(.week), "/albums?page=1&o=mv&t=w"), (.popular(.month), "/albums?page=1&o=mv&t=m"),
      (.category("single", "chinese"), "/albums/single/sub/chinese?page=1&o=mr&t=a"),
      (.detail("73"), "/album/73"), (.series(1), "/serialization/1"),
      (.weekly("22", "manga"), "/week/22?type=manga"),
    ] {
      try check(try jm.endpoint(f, page: 1).absoluteString.hasSuffix(suffix))
    }
    for tag in [true, false] {
      let u = try jm.endpoint(.search("测试+&x", tag: tag), page: 2)
      try check(
        u.absoluteString.contains("%2B%26x")
          && u.absoluteString.contains(tag ? "main_tag=3" : "main_tag=0"))
    }
    let raw = Data(
      """
      <div class="list-col"><div class="thumb-overlay-albums"><a href="/album/73/sample"><img title="Fallback"></a></div>
      <div class="video-title">A &amp; B</div><div class="tags"><a>Tag</a></div></div>
      <div class="list-col"><a href="/album/74"><img title="B"></a></div>
      <div class="search-pagination-total">共 1,134 部</div><ul class="pagination"><li class="active">1</li><li><a href="?page=2">2</a></li></ul>
      """.utf8)
    let first = try jm.parse(raw, feed: .latest, page: 1)
    try check(first.total == 1134 && first.next == 2 && first.items.map(\.id) == ["73", "74"])
    try check(
      first.items[0].title == "A & B" && first.items[0].tags == ["Tag"]
        && first.items[1].title == "B")
    try check(
      jm.permits(first.items[0].thumbnail!, cover: true)
        && jm.permits(first.items[1].preview!, cover: true))
    try check(!jm.permits(try jm.endpoint(.detail("73"), page: 1), cover: true))
    try await expect(.repeated) { _ = try jm.parse(raw, feed: .latest, page: 2) }
    let empty = try jm.parse(
      Data("<div class='search-pagination-total'>共 0 部</div>".utf8), feed: .latest, page: 1)
    try check(empty.items.isEmpty && empty.next == nil)
    try await expect(.format) {
      _ = try jm.parse(Data("<html>Challenge</html>".utf8), feed: .latest, page: 1)
    }
    try await expect(.login) {
      _ = try jm.parse(
        Data("<form action='/login'><input type=password></form>".utf8), feed: .latest, page: 1)
    }
    let detail = Data(
      "<span class=number>編號：JM73</span><div id=book-name>Title</div><span data-type=author><a>Name</a></span><span>上架日期 : 2019</span><span>更新日期 : 2026</span><span class=pagecount>页:24</span>"
        .utf8)
    let a = try jm.parse(detail, feed: .detail("73"), page: 1).items[0]
    try check(
      a.pages == 24 && a.authors == ["Name"] && a.published == "2019" && a.updated == "2026")
    try await expect(.format) { _ = try jm.parse(detail, feed: .detail("74"), page: 1) }
    let hot = try jm.parse(
      Data("<div class=tag-hot-main><a class=tag-block href='/search/photos?q=q'>T</a></div>".utf8),
      feed: .hotTags, page: 1)
    try check(hot.choices.first?.id == "T")
    let week = Data(
      """
      <ul><li class="week-time-item"><a href="/week/11"><p class="week-title">First</p><p class="week-time">May</p></a></li></ul>
      <ul class="nav-pills"><li><a href="/week?type=manga">Title</a></li></ul>
      <div class="video-text-block"><div><a href="/album/73/"><p class="video-title">A</p></a></div><p class=title-truncate><a>X</a></p></div>
      """.utf8)
    let issues = try jm.parse(week, feed: .issues, page: 1)
    try check(issues.choices.first?.id == "11" && issues.types.first?.id == "manga")
    try check(
      try jm.parse(week, feed: .weekly("11", "manga"), page: 1).items.first?.authors == ["X"])
    let series = Data(
      "<div class=list-item data-ctype=nohanman><a href='/album/74'><div class=video-title>S</div></a><div class=comic-ep>5</div></div>"
        .utf8)
    try check(try jm.parse(series, feed: .series(2), page: 1).items.first?.episode == "5")
    var cursor = DiscoveryCursor()
    try cursor.apply(first, number: 1)
    try await expect(.repeated) { try cursor.apply(.init(items: first.items, next: 3), number: 2) }
    try check(cursor.value.next == 2)
    try cursor.apply(.init(items: [first.items[1], try jm.item("75", title: "C")]), number: 2)
    try check(cursor.value.items.map(\.id) == ["73", "74", "75"] && cursor.value.next == nil)
    print(
      "PASS JM web contract fixtures: endpoints, age, permissions, parse, pagination, bad responses"
    )
    try await exerciseShiftingPages(jm, tmp)
    try await boundedBench(jm)
    try await exerciseSearch(jm, tmp, raw: raw)
    #if canImport(ImageIO)
      try await exerciseImages(jm, tmp)
    #endif
    let script = Script(raw)
    let service = DiscoveryService(
      source: jm, parent: tmp, fetch: { _, _ in try await script.get() })
    await script.reset([-1, 200])
    async let firstRequest = service.refresh(.latest)
    async let secondRequest = service.refresh(.latest)
    let both = try await (firstRequest, secondRequest)
    try check(both.0.items == both.1.items)
    try check(await script.calls == 2)
    await script.reset([0, 200, 403, 429])
    try await expect(.offline) { _ = try await service.refresh(.latest) }
    try check(await service.cached(.latest)?.items.count == 2)
    _ = try await service.refresh(.latest)
    try await expect(.restricted) { _ = try await service.refresh(.latest) }
    try check(await service.cached(.latest) == nil)
    try await expect(.throttle) { _ = try await service.refresh(.latest) }
    try await expect(.throttle) { _ = try await service.refresh(.popular(.week)) }
    try check(await script.calls == 6)
    print("PASS slow, merge, timeout, offline, reconnect, 403, 429 cooldown")
    let stats = DiscoveryStats()
    let pool = DiscoveryPool<Int>(2, stats: stats)
    let keep = Task {
      try await pool.value("shared", rank: 2) {
        stats.add("started")
        try await until { stats.count("cancel") == 1 }
        return 7
      }
    }
    try await until { stats.count("started") == 1 }
    let cancel = Task { try await pool.value("shared", rank: 3) { return 8 } }
    try await until { stats.count("merged") == 1 }
    cancel.cancel()
    do {
      _ = try await cancel.value
      try check(false)
    } catch is CancellationError {}
    try check(try await keep.value == 7)
    try check(stats.count("merged") == 1 && stats.count("cancel") == 1)
    print("PASS shared: started -> merged -> cancelled one waiter -> survivor received 7")
    let fast = (0..<200).map { i in
      Task {
        try await pool.value("row\(i)", rank: 1) {
          stats.add("rowsActive")
          try await until { Task.isCancelled }
          try Task.checkCancellation()
          return i
        }
      }
    }
    try await until { stats.count("rowsActive") == 2 }
    for t in fast { t.cancel() }
    for t in fast {
      do {
        _ = try await t.value
        try check(false)
      } catch is CancellationError {}
    }
    try check(try await pool.value("row0", rank: 4) { 42 } == 42)
    let store = DiscoveryStore(stats: stats, parent: tmp, budget: 16384)
    let epoch = await store.epoch()
    let sentinel = tmp.appendingPathComponent("Books")
    try Data("original".utf8).write(to: sentinel)
    for i in 1...240 {
      await store.save(Data(repeating: 7, count: 400), key: "\(i)", cover: true, epoch: epoch)
    }
    try check(try await store.size() <= 16384)
    await store.pressure()
    try check(await store.get("240", cover: true)?.count == 400)
    try check(
      await store.get("240", cover: true, now: Date(timeIntervalSinceNow: 86401 * 10)) == nil)
    try await store.clear()
    await store.save(Data([0]), key: "old", cover: true, epoch: epoch)
    try check(try await store.size() == 0)
    try check(try String(contentsOf: sentinel, encoding: .utf8) == "original")
    print(
      "PASS cancellation, 240 cache writes, eviction, expiry, pressure, isolation", stats.report())
  }
}

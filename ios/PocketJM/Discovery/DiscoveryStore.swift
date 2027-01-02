import Foundation

#if canImport(CryptoKit)
  import CryptoKit
#endif

// The only directory this actor can mutate is its own versioned cache root.
// Files have opaque names. Reads do not extend their freshness lifetime.
actor DiscoveryStore {
  private final class Entry: NSObject {
    let data: Data
    let saved: Date
    init(_ data: Data, date: Date) {
      self.data = data
      saved = date
    }
  }
  private struct Record {
    let size: Int
    let saved: Date
    var used: Date
  }
  private let directory: URL
  private let memory = NSCache<NSString, Entry>()
  private var index = [String: Record]()
  private var ready = false
  private let budget: Int
  private let stats: DiscoveryStats
  private var bytes = 0
  private var generation = 0
  private let fm = FileManager.default
  init(stats: DiscoveryStats, parent: URL? = nil, budget: Int = 128 * 1024 * 1024) {
    let base = parent ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    directory = base.appendingPathComponent("PocketJM-Discovery-v1", isDirectory: true)
    self.budget = budget
    self.stats = stats
    memory.totalCostLimit = 12 * 1024 * 1024
    memory.countLimit = 180
  }
  private func name(_ key: String, cover: Bool) -> String {
    let prefix = cover ? "c" : "p"
    #if canImport(CryptoKit)
      return prefix + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    #else
      // Linux-only harness. Never used for persistent iOS keys.
      return prefix + String(key.hashValue, radix: 16)
    #endif
  }
  private func lifetime(_ file: String) -> TimeInterval { file.first == "c" ? 86400 * 10 : 86400 }
  private func prepare() throws {
    guard !ready else { return }
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let keys: [URLResourceKey] = [
      .fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey,
    ]
    let now = Date()
    for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) {
      let key = url.lastPathComponent
      guard let info = try? url.resourceValues(forKeys: Set(keys)), info.isRegularFile == true,
        info.isSymbolicLink != true, let size = info.fileSize,
        let date = info.contentModificationDate,
        size > 0, size <= 8 * 1024 * 1024, now.timeIntervalSince(date) < lifetime(key), date <= now
      else {
        try? fm.removeItem(at: url)
        continue
      }
      index[key] = Record(size: size, saved: date, used: date)
      bytes += size
    }
    ready = true
    trim()
  }
  private func drop(_ id: String) {
    memory.removeObject(forKey: id as NSString)
    if let old = index.removeValue(forKey: id) { bytes -= old.size }
    do { try fm.removeItem(at: directory.appendingPathComponent(id)) } catch {
      if (error as NSError).code != NSFileNoSuchFileError { stats.add("diskDeleteError") }
    }
  }
  private func trim() {
    guard bytes > budget || index.count > 900 else { return }
    for (id, _) in index.sorted(by: { $0.value.used < $1.value.used }) {
      if bytes <= budget * 9 / 10 && index.count <= 810 { break }
      drop(id)
    }
  }
  func epoch() -> Int { generation }
  func get(_ key: String, cover: Bool, now: Date = Date()) -> Data? {
    let id = name(key, cover: cover)
    let kind = cover ? "cover" : "page"
    do {
      try prepare()
      if let info = index[id] {
        if now.timeIntervalSince(info.saved) >= lifetime(id) || info.saved > now {
          drop(id)
        } else {
          index[id]?.used = now
          if let value = memory.object(forKey: id as NSString) {
            stats.add(kind + ".ram")
            return value.data
          }
          let data = try Data(contentsOf: directory.appendingPathComponent(id))
          guard data.count == info.size else { throw DiscoveryError.format }
          memory.setObject(Entry(data, date: info.saved), forKey: id as NSString, cost: data.count)
          stats.add(kind + ".disk")
          return data
        }
      }
    } catch {
      stats.add("diskReadError")
      drop(id)
    }
    stats.add(kind + ".miss")
    return nil
  }
  func save(_ data: Data, key: String, cover: Bool, epoch: Int) {
    guard epoch == generation, !Task.isCancelled, !data.isEmpty,
      data.count <= min(budget, 8 * 1024 * 1024)
    else { return }
    do {
      try prepare()
      let id = name(key, cover: cover)
      let url = directory.appendingPathComponent(id)
      let now = Date()
      #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
      #else
        try data.write(to: url, options: .atomic)
      #endif
      bytes += data.count - (index[id]?.size ?? 0)
      index[id] = Record(size: data.count, saved: now, used: now)
      memory.setObject(Entry(data, date: now), forKey: id as NSString, cost: data.count)
      trim()
    } catch { stats.add("diskWriteError") }
  }
  func remove(_ key: String, cover: Bool) { drop(name(key, cover: cover)) }
  func pressure() { memory.removeAllObjects() }
  func clear() throws {
    generation += 1
    memory.removeAllObjects()
    index.removeAll()
    bytes = 0
    ready = false
    if fm.fileExists(atPath: directory.path) { try fm.removeItem(at: directory) }
  }
  func size() throws -> Int {
    try prepare()
    return bytes
  }
}

final class DiscoveryService: Sendable {
  let stats: DiscoveryStats
  let source: any DiscoverySource
  let store: DiscoveryStore
  let transport: DiscoveryHTTP
  private let pagePool: DiscoveryPool<DiscoveryPage>
  private let covers: DiscoveryPool<Data>
  #if canImport(ImageIO)
    let pixels: DiscoveryPixels
  #endif
  init(
    source: any DiscoverySource, parent: URL? = nil, fetch: DiscoveryHTTP.Fetch? = nil,
    concurrency: Int = 3
  ) {
    let metrics = DiscoveryStats()
    self.source = source
    stats = metrics
    store = DiscoveryStore(stats: metrics, parent: parent)
    transport = DiscoveryHTTP(stats: metrics, concurrency: concurrency, fetch: fetch)
    pagePool = DiscoveryPool(2, stats: metrics)
    covers = DiscoveryPool(3, stats: metrics)
    #if canImport(ImageIO)
      pixels = DiscoveryPixels(stats: metrics)
    #endif
  }
  func setBusy(_ value: Bool) async {
    await transport.setBusy(value)
    await pagePool.resize(value ? 1 : 2)
    await covers.resize(value ? 1 : 3)
    #if canImport(ImageIO)
      await pixels.pool.resize(value ? 1 : 2)
    #endif
  }
  func pressure() async {
    await store.pressure()
    #if canImport(ImageIO)
      await pixels.purge()
    #endif
  }
  func clear() async throws {
    try await store.clear()
    await pressure()
  }
  static func debounceSearch() async throws {
    try await Task.sleep(nanoseconds: 350_000_000)
    try Task.checkCancellation()
  }
  private func key(_ feed: DiscoveryFeed, _ page: Int) throws -> (URL, String) {
    let url = try source.endpoint(feed, page: page)
    guard source.permits(url, cover: false) else { throw DiscoveryError.permission }
    return (url, source.namespace + "|" + String(describing: feed) + "|" + String(page))
  }
  // Page N from an older ranking can be identical to today's page N-1.
  // Do not let a stale preview veto the network fetch. On recoverable failure
  // the caller can still try cached(_:page:) against its unchanged cursor.
  func initialSnapshot(_ feed: DiscoveryFeed, page: Int) async -> DiscoveryPage? {
    guard page == 1 else { return nil }
    return await cached(feed)
  }
  func cached(_ feed: DiscoveryFeed, page: Int = 1) async -> DiscoveryPage? {
    guard !feed.isSearch, let (_, k) = try? key(feed, page),
      let data = await store.get(k, cover: false)
    else { return nil }
    guard let result = try? JSONDecoder().decode(DiscoveryPage.self, from: data) else {
      await store.remove(k, cover: false)
      return nil
    }
    return result
  }
  func refresh(_ feed: DiscoveryFeed, page: Int = 1, rank: Int = 2) async throws -> DiscoveryPage {
    let (url, k) = try key(feed, page)
    return try await pagePool.value(k, rank: rank) { [self] in
      let started = DiscoveryStats.now
      let epoch = await store.epoch()
      do {
        let bytes = try await transport.load(url, cover: false, rank: rank)
        let parseStart = DiscoveryStats.now
        let result = try source.parse(bytes, feed: feed, page: page)
        stats.time("parse", since: parseStart)
        try Task.checkCancellation()
        if !feed.isSearch {
          await store.save(try JSONEncoder().encode(result), key: k, cover: false, epoch: epoch)
        }
        stats.time("section", since: started)
        return result
      } catch {
        if !(error is CancellationError) { stats.add("page.failure") }
        if let e = error as? DiscoveryError, !e.canUseStale { await store.remove(k, cover: false) }
        throw error
      }
    }
  }
  func coverData(_ url: URL, rank: Int = 2) async throws -> Data {
    guard source.permits(url, cover: true) else { throw DiscoveryError.permission }
    let k = source.namespace + "|" + url.absoluteString
    return try await covers.value(k, rank: rank) { [self] in
      let epoch = await store.epoch()
      if let data = await store.get(k, cover: true) { return data }
      let data = try await transport.load(url, cover: true, rank: rank)
      guard
        data.starts(with: [0xff, 0xd8, 0xff])
          || data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
          || (data.starts(with: [82, 73, 70, 70])
            && data.dropFirst(8).starts(with: [87, 69, 66, 80]))
      else { throw DiscoveryError.image }
      await store.save(data, key: k, cover: true, epoch: epoch)
      return data
    }
  }
}

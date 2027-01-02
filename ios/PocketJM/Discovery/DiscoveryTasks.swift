import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

// No search terms, IDs, URLs or response bodies in diagnostics.
final class DiscoveryStats: @unchecked Sendable {
  static var now: Double { ProcessInfo.processInfo.systemUptime }
  private let lock = NSLock()
  private var counters = [String: Int]()
  private var samples = [String: [Double]]()
  private var peak = 0
  func add(_ key: String, amount: Int = 1) {
    lock.lock()
    defer { lock.unlock() }
    counters[key, default: 0] += amount
  }
  func time(_ key: String, since: Double) {
    let ms = (Self.now - since) * 1000
    lock.lock()
    defer { lock.unlock() }
    if samples[key, default: []].count >= 250 { samples[key]?.removeFirst(50) }
    samples[key, default: []].append(ms)
    sampleMemory()
  }
  private func sampleMemory() {
    #if canImport(Darwin)
      var r = rusage()
      if getrusage(RUSAGE_SELF, &r) == 0 { peak = max(peak, Int(r.ru_maxrss)) }
    #elseif os(Linux)
      var r = rusage()
      if getrusage(Int32(RUSAGE_SELF.rawValue), &r) == 0 {
        peak = max(peak, Int(r.ru_maxrss) * 1024)
      }
    #endif
  }
  func count(_ key: String) -> Int {
    lock.lock()
    defer { lock.unlock() }
    return counters[key] ?? 0
  }
  func report() -> String {
    lock.lock()
    defer { lock.unlock() }
    sampleMemory()
    var lines = ["进程峰值 \(peak/1_048_576) MiB · 耗时 ms（样本数 / 中位 / 最大）"]
    for type in ["cover", "page"] {
      let hits = (counters[type + ".ram"] ?? 0) + (counters[type + ".disk"] ?? 0)
      let total = hits + (counters[type + ".miss"] ?? 0)
      if total > 0 { lines.append("\(type) 命中 \(hits)/\(total) · \(100*hits/total)%") }
    }
    for key in counters.keys.sorted() { lines.append("\(key) \(counters[key] ?? 0)") }
    for key in samples.keys.sorted() {
      let a = (samples[key] ?? []).sorted()
      if let last = a.last {
        lines.append(key + String(format: " %d / %.2f / %.2f", a.count, a[a.count / 2], last))
      }
    }
    return lines.joined(separator: "\n")
  }
}

// A waiter owns its own continuation. Only the last cancellation stops the producer.
// Keep its permit until the asynchronous producer has really terminated.
actor DiscoveryPool<Value: Sendable> {
  typealias Work = @Sendable () async throws -> Value
  private struct Entry {
    let serial: Int
    let work: Work
    var rank: Int
    var waiters: [UUID: CheckedContinuation<Value, Error>] = [:]
    var task: Task<Void, Never>?
  }
  private var entries = [String: Entry]()
  private var serial = 0
  private var active = 0
  private var limit: Int
  private let stats: DiscoveryStats
  init(_ limit: Int, stats: DiscoveryStats) {
    self.limit = max(1, limit)
    self.stats = stats
  }
  func resize(_ count: Int) {
    limit = max(1, count)
    pump()
  }
  func value(_ key: String, rank: Int, work: @escaping Work) async throws -> Value {
    let token = UUID()
    try Task.checkCancellation()
    let value = try await withTaskCancellationHandler(
      operation: {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Value, Error>) in
          if var e = entries[key] {
            e.rank = max(e.rank, rank)
            e.waiters[token] = c
            entries[key] = e
            stats.add("merged")
          } else {
            serial += 1
            entries[key] = Entry(serial: serial, work: work, rank: rank, waiters: [token: c])
          }
          pump()
        }
      }, onCancel: { Task { await self.cancel(key, token) } })
    try Task.checkCancellation()
    return value
  }
  private func cancel(_ key: String, _ token: UUID) {
    guard var e = entries[key], let c = e.waiters.removeValue(forKey: token) else { return }
    c.resume(throwing: CancellationError())
    stats.add("cancel")
    if e.waiters.isEmpty {
      entries[key] = nil
      e.task?.cancel()
    } else {
      entries[key] = e
    }
  }
  private func pump() {
    while active < limit,
      let (key, entry) = entries.filter({ $0.value.task == nil }).max(by: {
        ($0.value.rank, -$0.value.serial) < ($1.value.rank, -$1.value.serial)
      })
    {
      active += 1
      let action = entry.work
      let ticket = entry.serial
      entries[key]?.task = Task.detached(priority: .utility) {
        let result: Result<Value, Error>
        do {
          try Task.checkCancellation()
          result = .success(try await action())
        } catch { result = .failure(error) }
        await self.finish(key, ticket, result)
      }
    }
  }
  private func finish(_ key: String, _ ticket: Int, _ result: Result<Value, Error>) {
    active -= 1
    defer { pump() }
    guard let e = entries[key], e.serial == ticket else { return }
    entries[key] = nil
    for c in e.waiters.values { c.resume(with: result) }
  }
}

private actor DiscoveryRate {
  private var next = 0.0
  private var blocked = 0.0
  private var interval = 0.20
  func busy(_ value: Bool) { interval = value ? 0.65 : 0.20 }
  func cooldown(_ seconds: Double) {
    blocked = max(blocked, DiscoveryStats.now + max(5, seconds))
  }
  func wait() async throws {
    while true {
      try Task.checkCancellation()
      let time = DiscoveryStats.now
      if time < blocked { throw DiscoveryError.throttle }
      if time >= next {
        next = time + interval
        return
      }
      try await Task.sleep(nanoseconds: UInt64((next - time) * 1e9))
    }
  }
}

// Also used as the original OPDS transport's redirect and size guard.
final class DiscoveryTransferGuard: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  let limit: Int64
  init(limit: Int64) { self.limit = limit }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {}
  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
  }
}

struct DiscoveryHTTP: Sendable {
  typealias Fetch = @Sendable (URL, Int) async throws -> (Data, Int, Double?)
  private let fetch: Fetch
  private let pool: DiscoveryPool<Data>
  private let capacity: Int
  private let gate = DiscoveryRate()
  private let stats: DiscoveryStats
  init(stats: DiscoveryStats, concurrency: Int = 3, fetch: Fetch? = nil) {
    self.stats = stats
    capacity = max(1, min(concurrency, 3))
    pool = DiscoveryPool(capacity, stats: stats)
    if let custom = fetch {
      self.fetch = custom
      return
    }
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 9
    config.timeoutIntervalForResource = 17
    config.httpMaximumConnectionsPerHost = 3
    let session = URLSession(configuration: config)
    self.fetch = { url, limit in
      let guardDelegate = DiscoveryTransferGuard(limit: Int64(limit))
      let (file, response) = try await session.download(
        for: URLRequest(url: url), delegate: guardDelegate)
      defer { try? FileManager.default.removeItem(at: file) }
      guard let http = response as? HTTPURLResponse, http.url == url else {
        throw DiscoveryError.restricted
      }
      guard http.statusCode == 200 else {
        return (
          Data(), http.statusCode,
          http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
        )
      }
      let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size <= limit else { throw DiscoveryError.oversize }
      return (try Data(contentsOf: file), http.statusCode, nil)
    }
  }
  func setBusy(_ value: Bool) async {
    await gate.busy(value)
    await pool.resize(value ? 1 : capacity)
  }
  func load(_ url: URL, cover: Bool, rank: Int) async throws -> Data {
    let limit = cover ? 8 * 1024 * 1024 : 3 * 1024 * 1024
    let kind = cover ? "cover" : "page"
    return try await pool.value(kind + url.absoluteString, rank: rank) { [self] in
      for attempt in 0...1 {
        try await gate.wait()
        stats.add(kind + ".requests")
        let started = DiscoveryStats.now
        let problem: DiscoveryError
        do {
          let (data, status, retry) = try await fetch(url, limit)
          try Task.checkCancellation()
          stats.time(kind + ".network", since: started)
          switch status {
          case 200:
            guard !data.isEmpty else { throw DiscoveryError.format }
            guard data.count <= limit else { throw DiscoveryError.oversize }
            return data
          case 401: throw DiscoveryError.login
          case 403, 300...399: throw DiscoveryError.restricted
          case 429:
            await gate.cooldown(retry ?? 60)
            throw DiscoveryError.throttle
          case 503 where retry != nil:
            await gate.cooldown(retry ?? 60)
            throw DiscoveryError.throttle
          default: throw DiscoveryError.http(status)
          }
        } catch let e as URLError {
          try Task.checkCancellation()
          stats.time(kind + ".networkError", since: started)
          switch e.code {
          case .timedOut: problem = .timeout
          case .notConnectedToInternet, .dataNotAllowed: problem = .offline
          case .cancelled: problem = .oversize
          case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            problem = .tls
          default: problem = .network(e.errorCode)
          }
        } catch let e as DiscoveryError { problem = e } catch is CancellationError {
          throw CancellationError()
        } catch { throw DiscoveryError.network((error as NSError).code) }
        stats.add("httpFailure")
        guard attempt == 0, problem.retryable else { throw problem }
        stats.add("retry")
        try await Task.sleep(nanoseconds: 400_000_000)
      }
      throw DiscoveryError.timeout
    }
  }
}

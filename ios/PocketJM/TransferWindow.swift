import Foundation

// All mutations happen on the manager's MainActor. Identifiers are session-local.
// A scene change only affects future claims; it never releases a live owner.
struct TransferWindow {
    enum Lane: String { case foreground, system }
    private(set) var foreground = [Int:Int]()
    private(set) var system = [Int:Int]()
    private(set) var pending = IndexSet()
    private(set) var background = false
    private(set) var hybrid = false
    private(set) var limit = 4
    private var automatic = true
    private var completed = 0
    private var since: Double?
    private var rate = 0.0
    private var cooldown = 0
    var count: Int { foreground.count + system.count }
    var lane: Lane { hybrid && !background ? .foreground : .system }
    var capacity: Int {
        if lane == .system { return 24 }
        // The daemon can have hundreds of scheduled but idle tasks. Allow at
        // least one local slot when returning during a large handoff.
        return max(0, limit - foreground.count - min(limit-1,min(8,system.count)))
    }
    mutating func configure(mode: Int?, background: Bool) {
        hybrid = mode != nil
        automatic = mode == 0
        limit = [2,4,8,12,16].contains(mode ?? 0) ? (mode ?? 4) : 4
        self.background = background
        completed = 0; since = nil; rate = 0; cooldown = 0
    }
    mutating func setBackground(_ value: Bool) {
        if background != value { completed = 0; since = nil; rate = 0 }
        background = value
    }
    func hasOwner(_ page: Int) -> Bool { foreground[page] != nil || system[page] != nil }
    func accepts(_ page: Int, _ id: Int, _ lane: Lane, reconciling: Bool = false) -> Bool {
        if lane == .foreground { return foreground[page] == id }
        return system[page] == id || (reconciling && !hasOwner(page))
    }
    mutating func submit(_ page: Int) {
        if !hasOwner(page) { pending.insert(page) }
    }
    mutating func clearPending() { pending.removeAll() }
    mutating func clearSystem() { system.removeAll() }
    mutating func skip(_ page: Int) { pending.remove(page) }
    mutating func claim(_ page: Int, _ id: Int, _ lane: Lane, now: Double) -> Bool {
        guard !hasOwner(page) else { return false }
        pending.remove(page)
        if lane == .system { system[page] = id }
        else {
            foreground[page] = id
            if since == nil { since = now }
        }
        return true
    }
    mutating func finish(_ page: Int, _ id: Int, _ lane: Lane, success: Bool, now: Double) {
        guard accepts(page,id,lane) else { return }
        if lane == .system { system.removeValue(forKey:page); return }
        foreground.removeValue(forKey:page)
        guard !background, automatic else { return }
        guard success else {
            limit = max(2,limit/2)
            cooldown = 2; rate = 0; since = now; completed = 0
            return
        }
        if since == nil { since = now }
        completed += 1
        guard completed >= limit * 2 else { return }
        let sample = Double(completed)/max(0.001,now-(since ?? now))
        if cooldown > 0 { cooldown -= 1 }
        else if rate > 0 && sample < rate*0.82 { limit = max(2,limit-2); cooldown = 1 }
        else if sample >= 1.04*rate { limit = min(10,limit+2) }
        since = now; completed = 0; rate = sample
    }
}

// Wall time includes preparation and suspension. This sample is a separate,
// short rolling rate; only bytes of newly committed raw pages are credited.
struct ReceiptRate {
    private var marks: [(Double,Int64,Int)] = []
    mutating func reset(_ now: Double, _ bytes: Int64, _ count: Int) {
        marks = [(now,bytes,count)]
    }
    mutating func sample(_ now: Double, _ bytes: Int64, _ count: Int) -> String {
        if marks.isEmpty { reset(now,bytes,count) }
        marks.append((now,bytes,count))
        while marks.count > 2 && now-marks[1].0 >= 5 { marks.removeFirst() }
        let base = marks[0], elapsed = now-base.0
        guard elapsed > 0.05 else { return "正在采样…" }
        return String(format:"近 %.1f 秒 · %.2f MB/s · %.2f 页/秒",elapsed,
                      Double(max(0,bytes-base.1))/elapsed/1_000_000,Double(max(0,count-base.2))/elapsed)
    }
}

// Only candidates supplied by the native API client's existing image route list.
// Never send additional probes or change a signed URL, path, port or credentials.
struct ImageHostRanking {
    private var cost = [String: Double]()
    private var outstanding = [String: Int]()
    private var started = [Int:(String,Double)]()
    mutating func requestURL(_ source: URL, candidates: [String], index: Int, now: Double) -> URL {
        guard var parts = URLComponents(url:source,resolvingAgainstBaseURL:false),
              parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.hasPrefix("/media/photos/"), parts.fragment == nil,
              parts.queryItems?.allSatisfy({ $0.name == "v" }) ?? true else { return source }
        let hosts = candidates.prefix(3).filter { host in
            host.count <= 253 && host.contains(".") && host.utf8.allSatisfy {
                (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46
            }
        }
        guard hosts.count > 1 else { return source }
        func score(_ host: String) -> Double {
            (cost[host] ?? 100) * (1 + 0.07 * Double(outstanding[host] ?? 0))
        }
        guard let host = hosts.first(where:{ outstanding[$0] == nil }) ?? hosts.min(by:{score($0) < score($1)}) else { return source }
        parts.host = host
        guard let url = parts.url, url.host == host else { return source }
        started[index] = (host,now)
        outstanding[host,default:0] += 1
        return url
    }
    mutating func finished(_ index: Int, size: Int64?, now: Double) {
        guard let (host,start) = started.removeValue(forKey:index) else { return }
        outstanding[host] = max(0,(outstanding[host] ?? 1)-1)
        guard let size, size > 0 else { cost[host] = 100; return }
        let sample = max(0.001,now-start)/(0.55+0.45*min(5,Double(size)/200000))
        cost[host] = (cost[host] ?? sample)*0.75 + sample*0.25
    }
}

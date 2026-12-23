import Foundation

enum Routes {
    static let redirect = "https://jm365.work/3YeBdF"
    static let directory = "https://jmcomicgo.org"
    static let cacheKey = "verifiedOriginV11"

    static func validNumber(_ raw:String) -> String? {
        let s = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard (1...9).contains(s.utf8.count), s.first != "0",
              s.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return s
    }

    static func origin(_ value:String) -> String? {
        guard let c = URLComponents(string:value), c.scheme?.lowercased() == "https",
              c.user == nil, c.password == nil, c.port == nil || c.port == 443,
              let h = c.host?.lowercased(),
              h.range(of:#"^(?:www\.)?(?:18comic|jm-?comic|jm-?18|jm)[a-z0-9-]{0,12}\.[a-z]{2,12}$"#,options:.regularExpression) != nil,
              !["jmcomicgo.org","jm365.work","jm365.xyz"].contains(h),
              !["local","internal","localhost","onion","html","png","jpg","gif","js","css","webp","svg"].contains(String(h.split(separator:".").last ?? ""))
        else { return nil }
        return "https://" + h
    }

    static func published(_ html:String) -> [String] {
        let pattern = #"(?i)(?<![a-z0-9@./_-])(?:https://)?(?:www\.)?(?:18comic|jm)[a-z0-9-]{0,18}\.[a-z]{2,12}(?![a-z0-9@:._-])"#
        guard let rx = try? NSRegularExpression(pattern:pattern) else { return [] }
        var list = [String]()
        for hit in rx.matches(in:html,range:NSRange(html.startIndex...,in:html)) {
            guard let range = Range(hit.range,in:html) else { continue }
            let value = html[range].lowercased()
            if let item = origin(value.hasPrefix("https://") ? value : "https://"+value), !list.contains(item) {
                list.append(item)
            }
            if list.count >= 10 { break }
        }
        return list
    }

    static func candidates(cache:String?,resolved:String?,published:[String]) -> [String] {
        var result = [String]()
        for value in [cache,resolved].compactMap({$0}) + published + ["https://18comic.vip","https://jm-comic2.cc"] {
            if let s = origin(value), !result.contains(s) { result.append(s) }
        }
        return result
    }

    static func lookup(_ address:String,parse:Bool) async -> [String] {
        guard let url = URL(string:address) else { return [] }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 9
        let session = URLSession(configuration:cfg)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes,response) = try await session.data(from:url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let end = http.url, end.scheme == "https" else { return [] }
            if !parse { return [origin(end.absoluteString)].compactMap { $0 } }
            guard ["jmcomicgo.org","www.jmcomicgo.org"].contains(end.host ?? ""),bytes.count <= 2097152 else { return [] }
            return published(String(decoding:bytes,as:UTF8.self))
        } catch { return [] }
    }

    @MainActor static func attempt<T>(_ list:[String], operation:(String) async throws -> T) async throws -> T {
        var last:Error = URLError(.cannotFindHost)
        for host in list {
            try Task.checkCancellation()
            do { return try await operation(host) }
            catch {
                try Task.checkCancellation()
                if let stop = error as? StopDownload { throw stop }
                if (error as NSError).domain == NSCocoaErrorDomain { throw error }
                last = error
            }
        }
        throw last
    }
}
struct StopDownload: LocalizedError {
    let message:String
    init(_ value:String) { message = value }
    var errorDescription:String? { message }
}
#if ROUTE_TEST
@main struct RouteTest {
    @MainActor static func main() async throws {
        precondition(Routes.validNumber(" 12345 ") == "12345")
        for invalid in ["", "0","12/3","12?","1234567890","１２"] { precondition(Routes.validNumber(invalid) == nil) }
        let list = Routes.published(#"<a href="https://18comic.vip/path">18comic.vip</a> jm-comic2.cc https://unrelated.com jm.js http://jm123.org"#)
        precondition(list == ["https://18comic.vip","https://jm-comic2.cc"])
        for invalid in ["http://18comic.vip","https://jm3.local","https://jm:pwd@18comic.vip","https://localhost","https://18comic.vip.fake.net","https://jm3.cc:8000"] {
            precondition(Routes.origin(invalid) == nil)
        }
        let candidates = Routes.candidates(cache:list[1],resolved:list[0],published:list)
        precondition(candidates == list.reversed().map { $0 })
        var calls = 0
        let answer = try await Routes.attempt(candidates) { s -> String in
            calls += 1
            if calls == 1 { throw URLError(.timedOut) }
            return s
        }
        precondition(calls == 2 && answer == list[0])
        calls = 0
        do {
            let _:Int = try await Routes.attempt(list) { _ in calls += 1; throw StopDownload("blocked") }
            fatalError()
        } catch is StopDownload { precondition(calls == 1) }
        print("Route checks passed")
    }
}
#endif

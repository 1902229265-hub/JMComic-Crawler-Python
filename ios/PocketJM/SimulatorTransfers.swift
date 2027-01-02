#if targetEnvironment(simulator)
import Foundation
import ImageIO
import UIKit

// Runs on a throwaway simulator against a loopback HTTPS server. This exercises
// the actual image transports, callbacks, files and restoration, not OS suspension.
@MainActor enum SimulatorTransfers {
    private static let manager = BackgroundDownloads.shared
    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    static func run() async throws -> String {
        let deadline = now + 60
        while !manager.connectionReady || manager.busy || UIApplication.shared.applicationState != .active {
            if now >= deadline { throw Issue("Simulator transfer service unavailable") }
            try await Task.sleep(nanoseconds:50_000_000)
        }
        guard manager.job == nil else { throw Issue("Unexpected existing transfer") }
        PJWarm()
        let concurrent = ProcessInfo.processInfo.arguments.contains("--with-discovery")
        let discovery = concurrent ? try DiscoverySimulator.service() : nil
        let browsing = discovery.map { service in
            Task.detached(priority:.utility) { try await DiscoverySimulator.browse(service) }
        }
        defer { browsing?.cancel() }
        var front = [Double](), hybrid = [Double](), message = ""
        for enabled in [false,true,true,false,false,true] {
            let start = now
            let book: Book
            if enabled {
                book = try await mixed(code:"99128",flip:false)
            } else {
                book = try await Task.detached { try LocalEngine.download("sample",mode:16) }.value
            }
            let seconds = now-start
            try await verify(book,128)
            let rate = 128/max(0.001,seconds)
            if enabled { hybrid.append(rate) } else { front.append(rate) }
            message += String(format:"\n%@ 128 pages %.3fs %.3f pages/s",enabled ? "hybrid":"legacy",seconds,rate)
        }
        let ratio = hybrid.sorted()[1]/front.sorted()[1]
        message += String(format:"\nloopback simulator median ratio %.4f",ratio)
        let book = try await mixed(code:"99384",flip:true)
        try await verify(book,384)
        message += "\n10 logical round trips via production scene handlers, 384 ordered pages"
        message += String(format:"\nlegacy median %.3f hybrid median %.3f",front.sorted()[1],hybrid.sorted()[1])
        if let browsing, let discovery {
            browsing.cancel()
            try await browsing.value
            guard discovery.stats.count("page.requests") > 0, discovery.stats.count("cover.requests") > 0
            else {throw Issue("Concurrent discovery did not run")}
            message += "\nDisposable catalog only\n" + discovery.stats.report()
        }
        return message
    }

    private static func mixed(code:String,flip:Bool) async throws -> Book {
        let old = Set(Shelf.all().map(\.id))
        manager.start(code,hybridMode:16)
        var changes = 0, both = false, incomplete = false, sawForeground = false
        let timeout = now + 160
        while manager.busy || manager.job != nil {
            if now > timeout || manager.job?.paused == true {
                throw Issue("Transfer timed out \(manager.message) active \(manager.active) pending \(manager.queuedCount)")
            }
            if manager.foregroundCount > 0 { sawForeground = true }
            if flip && changes < 10 && manager.foregroundCount > 0 && manager.queuedCount > 0 {
                manager.enteredBackground()
                // Return synchronously for half the transitions and midway
                // through asynchronous submission for the other half.
                if changes % 2 == 0 { try await Task.sleep(nanoseconds:1_000_000) }
                if manager.systemCount > 0 { both = true }
                if manager.queuedCount > 0 { incomplete = true }
                manager.foreground()
                changes += 1
            }
            try await Task.sleep(nanoseconds:2_000_000)
        }
        guard sawForeground, !flip || (changes == 10 && both && incomplete) else {
            throw Issue("Did not exercise both lanes and an unfinished handoff \(changes)")
        }
        let fresh = Shelf.all().filter { !old.contains($0.id) }
        guard fresh.count == 1 else { throw Issue("Commit count \(fresh.count), \(manager.message)") }
        guard DiscoveryLinkIndex.map(fresh)[code]?.id == fresh[0].id else {throw Issue("Discovery link missing")}
        return fresh[0]
    }

    private static func verify(_ book: Book, _ count: Int) async throws {
        try await Task.detached {
            guard book.count == count, book.missing?.isEmpty != false, book.pendingCode == nil else {
                throw Issue("Loopback missing pages")
            }
            for i in 0..<count {
                try autoreleasepool {
                    guard let src = CGImageSourceCreateWithURL(book.page(i) as CFURL,nil),
                          let properties = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],
                          properties[kCGImagePropertyPixelWidth] as? Int == 128+i else {
                        throw Issue("Loopback page order \(i)")
                    }
                }
            }
            try FileManager.default.removeItem(at:book.folder)
            DiscoveryLinkIndex.remove(book.id)
        }.value
    }
}
#endif

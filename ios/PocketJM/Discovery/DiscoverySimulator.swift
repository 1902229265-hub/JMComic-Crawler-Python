#if os(iOS) && targetEnvironment(simulator)
  import UIKit
  import Foundation

  // Opt-in synthetic catalog for the disposable iOS simulator only. No remote requests.
  enum DiscoverySimulator {
    static func service() throws -> DiscoveryService {
      let source = try JMWeb(
        address: "https://jmtest.cc", covers: "", adult: true, authorized: true)
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiscoveryFixture")
        .appendingPathComponent(UUID().uuidString)
      let card = Data(
        "<div class='list-col'><a href='/album/99128'><div class='video-title'>PJ Discovery Fixture</div></a></div><div class='search-pagination-total'>共 1 部</div>"
          .utf8)
      let detail = Data(
        "<span class='number'>JM99128</span><div id='book-name'>PJ Discovery Fixture</div><span class='pagecount'>頁:128</span>"
          .utf8)
      let png = Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      )!
      return DiscoveryService(
        source: source, parent: folder,
        fetch: { url, _ in
          try await Task.sleep(nanoseconds: 50_000_000)
          switch url.path {
          case "/albums", "/search/photos": return (card, 200, nil)
          case "/album/99128": return (detail, 200, nil)
          case let path where path.hasPrefix("/media/albums/"): return (png, 200, nil)
          default: throw DiscoveryError.permission
          }
        })
    }
    static func browse(_ service: DiscoveryService) async throws {
      await service.setBusy(true)
      var page = 1
      do {
        while !Task.isCancelled {
          let start = DiscoveryStats.now
          let result = try await service.refresh(.latest)
          guard result.items.first?.id == "99128" else { throw Issue("Discovery simulator parse") }
          let url = try JMWeb(
            address: "https://jmtest.cc", covers: "", adult: true, authorized: true
          )
          .item(String(page), title: "Fixture").thumbnail!
          _ = try await service.pixels.load(url, large: false, service: service)
          service.stats.time("synthetic.sectionAndTile", since: start)
          page += 1
        }
      } catch is CancellationError { return }
    }
  }
#endif

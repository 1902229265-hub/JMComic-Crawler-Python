#if canImport(UIKit)
  import Foundation
  import SwiftUI

  // This association is outside book.json and never used to delete/modify a book.
  // Only trust a code supplied by the original downloader; titles are not unique.
  enum DiscoveryLinkIndex {
    private static func key(_ id: UUID) -> String { "jm.discovery.book." + id.uuidString }
    static func record(_ book: Book, code: String) {
      guard Routes.validNumber(code) == code else { return }
      UserDefaults.standard.set(code, forKey: key(book.id))
    }
    static func remove(_ id: UUID) { UserDefaults.standard.removeObject(forKey: key(id)) }
    static func map(_ books: [Book]) -> [String: Book] {
      var result = [String: Book]()
      for book in books {
        guard let id = book.pendingCode ?? UserDefaults.standard.string(forKey: key(book.id)),
          Routes.validNumber(id) == id
        else { continue }
        if result[id]?.hasGaps != false { result[id] = book }
      }
      return result
    }
  }

  enum DiscoveryAction {
    case read(UUID)
    case download(String)
    case repair(String)
    case progress
  }

  @MainActor
  final class DiscoveryContext: ObservableObject {
    let service: DiscoveryService
    let select: (DiscoveryAction) -> Void
    let opened = DiscoveryStats.now
    @Published var books = [String: Book]()
    @Published var reveal = false
    @Published var downloadCode: String?
    @Published var blocked = true
    var known = false
    private var seen = [String: Bool]()
    init(_ service: DiscoveryService, select: @escaping (DiscoveryAction) -> Void) {
      self.service = service
      self.select = select
    }
    func mark(_ name: String) {
      if seen[name] == nil {
        seen[name] = true
        service.stats.time(name, since: opened)
      }
    }
    func observe(_ manager: BackgroundDownloads) async {
      let code = manager.job?.code ?? manager.discoveryPlanningCode
      let active = manager.busy || manager.job != nil
      if downloadCode != code { downloadCode = code }
      if blocked != active { blocked = active }
      await service.setBusy(active)
    }
    func reload() async {
      let map = await Task.detached(priority: .utility) { DiscoveryLinkIndex.map(Shelf.all()) }
        .value
      if !Task.isCancelled {
        known = true
        books = map
      }
    }
  }
#endif

#if canImport(ImageIO)
  import Foundation
  import ImageIO
  import CoreGraphics

  // Immutable, decoded thumbnail. A preview is a separate demand with its own key.
  final class DiscoveryBitmap: @unchecked Sendable {
    let image: CGImage
    let created = DiscoveryStats.now
    init(_ data: Data, limit: Int) throws {
      guard
        let src = CGImageSourceCreateWithData(
          data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
        CGImageSourceGetStatus(src) == .statusComplete,
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
        let w = props[kCGImagePropertyPixelWidth] as? Int,
        let h = props[kCGImagePropertyPixelHeight] as? Int,
        w > 0, h > 0, w <= 40_000_000 / h
      else { throw DiscoveryError.image }
      let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: limit,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      guard let result = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
        throw DiscoveryError.image
      }
      image = result
    }
  }

  actor DiscoveryPixels {
    let pool: DiscoveryPool<DiscoveryBitmap>
    private let memory = NSCache<NSString, DiscoveryBitmap>()
    private var generation = 0
    init(stats: DiscoveryStats) {
      pool = DiscoveryPool(2, stats: stats)
      memory.totalCostLimit = 36 * 1024 * 1024
      memory.countLimit = 100
    }
    func purge() {
      generation += 1
      memory.removeAllObjects()
    }

    func load(_ url: URL, large: Bool, service: DiscoveryService) async throws -> DiscoveryBitmap {
      try Task.checkCancellation()
      let key = (large ? "preview:" : "tile:") + url.absoluteString
      if let value = memory.object(forKey: key as NSString),
        DiscoveryStats.now - value.created < 600
      {
        service.stats.add("cover.decodedHit")
        return value
      }
      let rank = large ? 5 : 3
      let epoch = generation
      let start = DiscoveryStats.now
      let value = try await pool.value(key, rank: rank) {
        let data = try await service.coverData(url, rank: rank)
        try Task.checkCancellation()
        let decode = DiscoveryStats.now
        do {
          let bitmap = try autoreleasepool { try DiscoveryBitmap(data, limit: large ? 2048 : 360) }
          service.stats.time("image.decode", since: decode)
          return bitmap
        } catch {
          await service.store.remove(
            service.source.namespace + "|" + url.absoluteString, cover: true)
          throw DiscoveryError.image
        }
      }
      try Task.checkCancellation()
      if generation == epoch {
        memory.setObject(
          value, forKey: key as NSString, cost: value.image.bytesPerRow * value.image.height)
      }
      service.stats.time(large ? "preview" : "tile", since: start)
      return value
    }
  }
#endif

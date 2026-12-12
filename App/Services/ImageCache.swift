import SwiftUI
import UIKit

/// Keeps article pictures on the phone so they show instantly and work offline.
final class ImageCache {
    static let shared = ImageCache()

    /// Keyed by address and size, so a small list thumbnail is never stretched into a big picture.
    private let memory = NSCache<NSString, UIImage>()
    private let session: URLSession

    private init() {
        let cache = URLCache(memoryCapacity: 30 * 1024 * 1024, diskCapacity: 600 * 1024 * 1024, directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Images"))
        let config = URLSessionConfiguration.default
        config.urlCache = cache
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config)
        memory.totalCostLimit = 80 * 1024 * 1024
    }

    private func key(_ url: URL, _ maxPixel: CGFloat) -> NSString {
        "\(Int(maxPixel))|\(url.absoluteString)" as NSString
    }

    func cached(_ url: URL, maxPixel: CGFloat = 1400) -> UIImage? {
        memory.object(forKey: key(url, maxPixel))
    }

    func image(for url: URL, maxPixel: CGFloat = 1400) async -> UIImage? {
        if let hit = memory.object(forKey: key(url, maxPixel)) { return hit }
        guard let (data, _) = try? await session.data(from: url) else { return nil }
        let image = await Task.detached(priority: .userInitiated) { Self.downsample(data, maxPixel: maxPixel) }.value
        if let image {
            memory.setObject(image, forKey: key(url, maxPixel), cost: Int(image.size.width * image.size.height * 4))
        }
        return image
    }

    func prefetch<S: Sequence>(_ urls: S) where S.Element == URL {
        for url in urls {
            session.dataTask(with: url).resume()
        }
    }

    private static func downsample(_ data: Data, maxPixel: CGFloat) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// A picture loaded through the cache, with a quiet placeholder while it loads.
struct CachedImage<Placeholder: View>: View {
    let url: URL?
    var maxPixel: CGFloat = 1400
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable()
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url else { return }
            if let hit = ImageCache.shared.cached(url, maxPixel: maxPixel) { image = hit; return }
            let loaded = await ImageCache.shared.image(for: url, maxPixel: maxPixel)
            withAnimation(.easeOut(duration: 0.2)) { image = loaded }
        }
    }
}

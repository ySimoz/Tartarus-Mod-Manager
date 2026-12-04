import AppKit
import ImageIO
import SwiftUI

private enum DecodedImagePayload: Sendable {
    case cgImage(CGImage, Int)
    case rawData(Data)
}

@MainActor
final class SessionImageCache {
    static let shared = SessionImageCache()
    nonisolated static let maxImageBytes = 16 * 1024 * 1024

    nonisolated static func isAllowedImageURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" || scheme == "http"
    }

    private let cache: NSCache<NSURL, NSImage>
    private let session: URLSession
    private var inFlight: [URL: Task<DecodedImagePayload?, Never>] = [:]

    init(session: URLSession? = nil) {
        let imageCache = NSCache<NSURL, NSImage>()
        imageCache.countLimit = 250
        imageCache.totalCostLimit = 64 * 1024 * 1024
        self.cache = imageCache

        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.urlCache = URLCache(
                memoryCapacity: 32 * 1024 * 1024,
                diskCapacity: 128 * 1024 * 1024
            )
            config.requestCachePolicy = .returnCacheDataElseLoad
            self.session = URLSession(configuration: config)
        }
    }

    func cachedImage(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: NSImage, for url: URL, cost: Int = 0) {
        cache.setObject(image, forKey: url as NSURL, cost: cost)
    }

    func removeAll() {
        cache.removeAllObjects()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
    }

    func loadImage(for url: URL) async -> NSImage? {
        guard Self.isAllowedImageURL(url) else {
            return nil
        }
        if let hit = cache.object(forKey: url as NSURL) {
            return hit
        }

        let task: Task<DecodedImagePayload?, Never>
        if let existing = inFlight[url] {
            task = existing
        } else {
            let session = self.session
            let created = Task.detached(priority: .utility) { () -> DecodedImagePayload? in
                var request = URLRequest(url: url)
                request.timeoutInterval = 15
                guard let (data, response) = try? await session.data(for: request),
                      let http = response as? HTTPURLResponse,
                      (200 ..< 300).contains(http.statusCode),
                      data.count <= Self.maxImageBytes else {
                    return nil
                }
                if let source = CGImageSourceCreateWithData(data as CFData, nil),
                   let cgImage = CGImageSourceCreateImageAtIndex(
                       source,
                       0,
                       [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                   ) {
                    return .cgImage(cgImage, data.count)
                }
                return .rawData(data)
            }
            inFlight[url] = created
            task = created
        }

        let payload = await task.value
        inFlight[url] = nil

        if let hit = cache.object(forKey: url as NSURL) {
            return hit
        }

        guard let payload else {
            return nil
        }

        let image: NSImage
        let cost: Int
        switch payload {
        case let .cgImage(cgImage, byteCount):
            image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            cost = byteCount
        case let .rawData(data):
            guard let decoded = NSImage(data: data) else {
                return nil
            }
            image = decoded
            cost = data.count
        }
        cache.setObject(image, forKey: url as NSURL, cost: cost)
        return image
    }
}

struct CachedAsyncImage<Content: View, Placeholder: View, Failure: View>: View {
    let url: URL?
    let cache: SessionImageCache
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder
    @ViewBuilder let failure: () -> Failure

    @State private var loadedImage: NSImage?
    @State private var didFail = false

    init(
        url: URL?,
        cache: SessionImageCache = .shared,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.cache = cache
        self.content = content
        self.placeholder = placeholder
        self.failure = failure
    }

    var body: some View {
        let cached = url.flatMap { cache.cachedImage(for: $0) }
        let image = cached ?? loadedImage
        Group {
            if let image {
                content(Image(nsImage: image))
            } else if didFail || url == nil {
                failure()
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url else {
                if loadedImage != nil { loadedImage = nil }
                if didFail { didFail = false }
                return
            }
            if cache.cachedImage(for: url) != nil {
                return
            }
            if didFail { didFail = false }
            if loadedImage != nil { loadedImage = nil }
            if let fetched = await cache.loadImage(for: url) {
                loadedImage = fetched
            } else {
                didFail = true
            }
        }
    }
}

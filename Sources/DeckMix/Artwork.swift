import AVFoundation
import AppKit
import ImageIO
import SwiftUI

/// Small thumbnails of track artwork: rekordbox/USB artwork files, else the art embedded in the file.
final class ArtworkCache {
    static let shared = ArtworkCache()
    private let cache = NSCache<NSString, NSImage>()
    private var misses = Set<String>()
    private let lock = NSLock()

    static func key(_ t: Track) -> String { t.artwork ?? t.url.path }

    func cached(_ t: Track) -> NSImage? { cache.object(forKey: ArtworkCache.key(t) as NSString) }

    func load(_ t: Track) async -> NSImage? {
        let key = ArtworkCache.key(t)
        if let img = cache.object(forKey: key as NSString) { return img }
        if lock.withLock({ misses.contains(key) }) { return nil }
        var img: NSImage?
        if let p = t.artwork, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil) {
            img = ArtworkCache.thumb(src)
        }
        if img == nil, let items = try? await AVURLAsset(url: t.url).load(.commonMetadata) {
            for item in items where item.commonKey == .commonKeyArtwork {
                if let data = try? await item.load(.dataValue), let src = CGImageSourceCreateWithData(data as CFData, nil) {
                    img = ArtworkCache.thumb(src)
                    break
                }
            }
        }
        if let img { cache.setObject(img, forKey: key as NSString) } else { lock.withLock { _ = misses.insert(key) } }
        return img
    }

    private static func thumb(_ src: CGImageSource) -> NSImage? {
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 128,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }
}

struct ArtworkView: View {
    let track: Track
    var size: CGFloat = 26
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: V.rounding).fill(V.textComponentBg)
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note").font(.system(size: size * 0.4)).foregroundStyle(V.iconOff.opacity(0.6))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: V.rounding))
        .task(id: ArtworkCache.key(track)) {
            image = ArtworkCache.shared.cached(track)
            if image == nil { image = await ArtworkCache.shared.load(track) }
        }
    }
}

import AppKit
import ImageIO

/// Images as the other devices, and this Mac's store, can use them.
enum SyncImage {
    /// The image at `url` as PNG or JPEG, or nil if it is gone, unreadable or too big.
    static func outgoing(_ url: URL) -> Data? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= SyncClient.imageLimit,
              let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        if isPNG(data) || data.starts(with: [0xFF, 0xD8, 0xFF]) { return data }
        guard let image = upright(data) else { return nil }
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let converted = NSBitmapImageRep(cgImage: image)
            .representation(using: isOpaque ? .jpeg : .png, properties: isOpaque ? [.compressionFactor: 0.9] : [:])
        return converted.flatMap { $0.count <= SyncClient.imageLimit ? $0 : nil }
    }

    /// The store and paste code take images to be PNG.
    static func png(_ data: Data) -> Data? {
        if isPNG(data) { return data }
        return upright(data).flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }

    private static func isPNG(_ data: Data) -> Bool { data.starts(with: [0x89, 0x50, 0x4E, 0x47]) }

    /// Turned the way its EXIF orientation says; a PNG made from it has none.
    private static func upright(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap {
            CGImageSourceCreateThumbnailAtIndex($0, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary)
        }
    }
}

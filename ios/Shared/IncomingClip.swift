import UIKit
import UniformTypeIdentifiers

/// A clip made on this device, from the clipboard or the share sheet.
struct IncomingClip {
    var clip: SyncClip
    var image: Data?

    init?(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = trimmed.contains(where: \.isWhitespace) ? nil : URL(string: trimmed)
        let isLink = ["http", "https"].contains(url?.scheme?.lowercased()) && url?.host != nil
        clip = SyncClip(type: isLink ? "link" : "text", text: text, app: UIDevice.current.model, created: Self.now)
    }

    /// PNG and JPEG are kept as they are; the other devices may not read the rest.
    init?(imageData: Data) {
        let isCommon = imageData.starts(with: [0x89, 0x50, 0x4E, 0x47]) || imageData.starts(with: [0xFF, 0xD8, 0xFF])
        guard let data = isCommon ? imageData : UIImage(data: imageData).flatMap(Self.converted),
              data.count <= SyncClient.imageLimit else { return nil }
        image = data
        clip = SyncClip(type: "image", app: UIDevice.current.model, created: Self.now)
    }

    private static func converted(_ image: UIImage) -> Data? {
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.cgImage?.alphaInfo ?? .none)
        return isOpaque ? image.jpegData(compressionQuality: 0.9) : image.pngData()
    }

    private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func load(from provider: NSItemProvider) async -> IncomingClip? {
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let data: Data? = await withCheckedContinuation { done in
                _ = provider.loadDataRepresentation(for: .image) { data, _ in done.resume(returning: data) }
            }
            return data.flatMap(IncomingClip.init(imageData:))
        }
        if provider.canLoadObject(ofClass: URL.self) {
            let url: URL? = await withCheckedContinuation { done in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
            }
            if let url, !url.isFileURL { return IncomingClip(text: url.absoluteString) }
        }
        // Some apps offer text only as public.plain-text, which String does not load.
        guard provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) else { return nil }
        let text: String? = await withCheckedContinuation { done in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) { item, _ in
                done.resume(returning: (item as? String) ?? (item as? NSAttributedString)?.string
                    ?? (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
                    ?? (item as? URL).flatMap { try? String(contentsOf: $0, encoding: .utf8) })
            }
        }
        return text.flatMap(IncomingClip.init(text:))
    }
}

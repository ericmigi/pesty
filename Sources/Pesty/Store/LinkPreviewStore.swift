import AppKit
import CryptoKit
import ImageIO
import LinkPresentation
import Observation
import UniformTypeIdentifiers

struct LinkPreview: Codable, Equatable {
    var title: String?
    var imageFileName: String?
}

/// Decides which copied links may be opened for a preview. Opening some links
/// has consequences: a sign-in, reset or invitation link may work only once,
/// and an address on the local network is nobody's business. When in doubt the
/// card stays as it is.
enum LinkPreviewPolicy {
    /// Telling wherever they appear, also inside a word like "resetPassword".
    private static let sensitiveParts = [
        "token", "secret", "passwor", "signin", "sign-in", "sign_in", "logout", "oauth", "session", "signature",
        "credential", "apikey", "api-key", "api_key", "access_key", "x-amz-", "verif", "invit", "unsubscribe"
    ]
    /// Too common as part of other words ("author", "blogin") to count there.
    private static let sensitiveWords: Set<String> = [
        "auth", "login", "sso", "jwt", "otp", "magic", "reset", "confirm", "activate", "account", "accounts"
    ]
    private static let sensitiveParameters: Set<String> = ["key", "code", "sig", "state", "hash", "id_hash", "pwd", "pw"]

    static func url(for item: ClipItem) -> URL? {
        guard item.type == .link,
              let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: text), allows(url) else { return nil }
        return url
    }

    /// The page of any web link, for when the user asks for it. Public sites
    /// are asked for their secure address, since macOS refuses the other one.
    static func urlOnRequest(for item: ClipItem) -> URL? {
        guard item.type == .link,
              let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              var parts = URLComponents(string: text), let host = parts.host?.lowercased(), !host.isEmpty,
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme) else { return nil }
        if scheme == "http", isPublic(host), parts.port == nil || parts.port == 80 {
            parts.scheme = "https"
            parts.port = nil
        }
        return parts.url
    }

    static func allows(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased(), isPublic(host) else { return false }
        let address = url.absoluteString.lowercased()
        guard !sensitiveParts.contains(where: address.contains) else { return false }
        let words = address.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard sensitiveWords.isDisjoint(with: words) else { return false }
        let parameters = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard sensitiveParameters.isDisjoint(with: parameters.map { $0.name.lowercased() }) else { return false }
        // A long unbroken run of letters and digits is an identifier someone
        // was given, such as a share link or a one-time code.
        return !words.contains { $0.count >= 24 && $0.contains(where: \.isNumber) }
    }

    /// Where a page that was opened may go on to. It may not reach into the
    /// local network, unless the user opened that very server, or open other apps.
    static func allowsNavigation(to url: URL, from opened: URL, isMainFrame: Bool) -> Bool {
        let scheme = url.scheme?.lowercased(), openedScheme = opened.scheme?.lowercased()
        if let host = url.host?.lowercased(), !host.isEmpty, host == opened.host?.lowercased(),
           scheme == openedScheme ? url.port == opened.port : scheme == "https" && openedScheme == "http" { return true }
        return switch scheme {
        case "https": isPublic(url.host?.lowercased() ?? "")
        case "about": true
        case "blob", "data": !isMainFrame
        default: false
        }
    }

    private static func isPublic(_ host: String) -> Bool {
        guard host.contains("."), !host.contains(":"), !host.hasSuffix(".") else { return false }
        let last = host.split(separator: ".").last ?? ""
        // An all-numeric last label is an IPv4 address.
        guard !last.isEmpty, !last.allSatisfy(\.isNumber) else { return false }
        return !["local", "localhost", "internal", "intranet", "lan", "home", "corp", "test", "arpa"].contains(String(last))
    }
}

/// Titles and pictures of copied links. Off unless the user turns it on, since
/// it contacts the sites whose links were copied without being asked, and even
/// then only for links whose card is on screen.
@Observable
@MainActor
final class LinkPreviewStore {
    static let metadataKey = "link-previews"
    nonisolated private static let maxPixels = 640

    private(set) var previews: [String: LinkPreview] { didSet { revision += 1 } }
    private(set) var isEnabled = false { didSet { revision += 1 } }
    @ObservationIgnored private(set) var revision = 0
    /// Being fetched, or failed this session.
    @ObservationIgnored private var attempted: Set<String> = []
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let persist: ([String: LinkPreview]) -> Void
    @ObservationIgnored private let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 60
        return cache
    }()

    @ObservationIgnored private let backdrops = NSCache<NSString, NSImage>()

    init(directory: URL, previews: [String: LinkPreview], persist: @escaping ([String: LinkPreview]) -> Void) {
        self.directory = directory
        self.previews = previews
        self.persist = persist
    }

    static func key(for item: ClipItem) -> String? {
        item.type == .link ? item.text?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    func preview(for item: ClipItem) -> LinkPreview? {
        guard isEnabled, !previews.isEmpty, let key = Self.key(for: item) else { return nil }
        return previews[key]
    }

    func image(for item: ClipItem) -> NSImage? {
        guard let name = preview(for: item)?.imageFileName else { return nil }
        if let cached = images.object(forKey: name as NSString) { return cached }
        guard let image = NSImage(contentsOf: directory.appendingPathComponent(name)) else { return nil }
        images.setObject(image, forKey: name as NSString)
        return image
    }

    /// The colors of the picture, to put behind it. Stretched from a few
    /// pixels it looks blurred, without a filter to run while scrolling.
    func backdrop(for item: ClipItem) -> NSImage? {
        guard let name = preview(for: item)?.imageFileName else { return nil }
        if let cached = backdrops.object(forKey: name as NSString) { return cached }
        guard let image = image(for: item)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        guard let small = context.makeImage() else { return nil }
        let backdrop = NSImage(cgImage: small, size: NSSize(width: 8, height: 8))
        backdrops.setObject(backdrop, forKey: name as NSString)
        return backdrop
    }

    func enable() { isEnabled = true }

    /// Turning previews off also removes what was downloaded.
    func disableAndClear() {
        isEnabled = false
        attempted = []
        images.removeAllObjects()
        backdrops.removeAllObjects()
        try? FileManager.default.removeItem(at: directory)
        guard !previews.isEmpty else { return }
        previews = [:]
        persist(previews)
    }

    func retain(_ keys: Set<String>) {
        attempted.formIntersection(keys)
        let stale = previews.filter { !keys.contains($0.key) }
        guard !stale.isEmpty else { return }
        for (key, preview) in stale {
            previews[key] = nil
            if let name = preview.imageFileName {
                images.removeObject(forKey: name as NSString)
                backdrops.removeObject(forKey: name as NSString)
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        persist(previews)
    }

    /// Called by a link's card while it is on screen; leaving the screen
    /// cancels the task and with it the request.
    func load(_ item: ClipItem) async {
        guard isEnabled, let key = Self.key(for: item), previews[key] == nil,
              let url = LinkPreviewPolicy.url(for: item), !attempted.contains(key) else { return }
        // Scrolling past a card is not looking at it.
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled, isEnabled, attempted.insert(key).inserted else { return }

        let provider = LPMetadataProvider()
        provider.timeout = 10
        let metadata = await withTaskCancellationHandler {
            try? await provider.startFetchingMetadata(for: url)
        } onCancel: {
            provider.cancel()
        }
        guard !Task.isCancelled else { attempted.remove(key); return }
        guard let metadata else { return }
        var data = await Self.imageData(from: metadata.imageProvider)
        // A post without a picture has its author's. A mere favicon is too small to show.
        if data == nil { data = await Self.imageData(from: metadata.iconProvider, minPixels: 120) }
        guard isEnabled else { return }

        var summary: String?
        #if !MAS
        // Not public, so not for the App Store.
        if metadata.responds(to: NSSelectorFromString("summary")) { summary = metadata.value(forKey: "summary") as? String }
        #endif
        var preview = LinkPreview(title: Self.title(metadata.title, summary: summary, url: metadata.url ?? url))
        if let data { preview.imageFileName = store(data, for: key) }
        previews[key] = preview
        persist(previews)
    }

    /// The title of a post on X is its author and a count of likes; the post
    /// itself is in the summary.
    nonisolated static func title(_ title: String?, summary: String?, url: URL) -> String? {
        func oneLine(_ text: String?) -> String {
            (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let isPost = ["x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com"]
            .contains(url.host?.lowercased() ?? "") && url.pathComponents.contains("status")
        let name = oneLine(isPost ? title?.split(whereSeparator: \.isNewline).first.map(String.init) : title)
        let post = isPost ? oneLine(summary) : ""
        let parts = [name.contains(post) ? "" : post, name].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " — ")
    }

    private func store(_ data: Data, for key: String) -> String? {
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".jpg"
        let url = directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return name
        } catch { return nil }
    }

    /// Downsampled and re-encoded, so a site's original file is never kept.
    nonisolated private static func imageData(from provider: NSItemProvider?, minPixels: Int = 0) async -> Data? {
        guard let provider, provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return nil }
        return await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                continuation.resume(returning: data.flatMap { downsample($0, minPixels: minPixels) })
            }
        }
    }

    nonisolated static func downsample(_ data: Data, minPixels: Int = 0) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              max(image.width, image.height) >= minPixels else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
}

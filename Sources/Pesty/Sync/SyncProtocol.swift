import CryptoKit
import Foundation

/// What the Mac, iPad and Android apps agree on. The iOS app compiles this
/// same file; `SyncProtocol.kt` is the Android copy. The test vector in the
/// tests of all three keeps them compatible.
///
/// A record's plaintext is a 4-byte big-endian length, that many bytes of
/// JSON (`SyncClip`), then the image bytes, if any. It is sealed with
/// AES-256-GCM as nonce, ciphertext, tag, with the record id as associated
/// data, so the server cannot swap one record's content for another's.
struct SyncClip: Codable, Equatable {
    struct Board: Codable, Equatable {
        var id: String
        var name: String
        var color: String
    }

    var type: String
    var text: String?
    var rtf: Data?
    var html: Data?
    var color: String?
    var imageHash: String?
    var app: String?
    var appID: String?
    var title: String?
    /// Milliseconds since 1970.
    var created: Int64
    /// The pinboard the clip is on, or nil for history.
    var board: Board?

    var date: Date { Date(timeIntervalSince1970: Double(created) / 1000) }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

enum SyncError: Error { case badRecord, status(Int) }

struct SyncPairing: Equatable {
    let url: URL
    let key: Data

    init?(link: URL) {
        guard link.scheme == "pesty", link.host == "pair",
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems,
              let url = items.first(where: { $0.name == "url" })?.value.flatMap(URL.init(string:)),
              url.host != nil, url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1"),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let text = items.first(where: { $0.name == "key" })?.value else { return nil }
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let key = Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)),
              key.count == 32 else { return nil }
        self.url = url
        self.key = key
    }

    var link: URL {
        var parts = URLComponents()
        parts.scheme = "pesty"
        parts.host = "pair"
        let text = key.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        parts.queryItems = [.init(name: "url", value: url.absoluteString), .init(name: "key", value: text)]
        return parts.url!
    }

    /// Where the server answers on its own network, for when Tailscale is off.
    var lanURL: URL? {
        guard url.scheme == "https", let name = url.host?.split(separator: ".").first else { return nil }
        return URL(string: "https://\(name).local:8443")
    }

    private func derive(_ label: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: SymmetricKey(data: key)))
    }

    var token: String { derive("pesty-sync-auth").map { String(format: "%02x", $0) }.joined() }

    func seal(_ json: Data, image: Data?, id: String, nonce: AES.GCM.Nonce = .init()) throws -> Data {
        var plain = withUnsafeBytes(of: UInt32(json.count).bigEndian) { Data($0) }
        plain += json
        if let image { plain += image }
        return try AES.GCM.seal(plain, using: SymmetricKey(data: derive("pesty-sync-encrypt")),
                                nonce: nonce, authenticating: Data(id.utf8)).combined!
    }

    func open(_ blob: Data, id: String) throws -> (json: Data, image: Data?) {
        let plain = try AES.GCM.open(.init(combined: blob), using: SymmetricKey(data: derive("pesty-sync-encrypt")),
                                     authenticating: Data(id.utf8))
        guard plain.count >= 4 else { throw SyncError.badRecord }
        let length = plain.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard plain.count >= 4 + length else { throw SyncError.badRecord }
        let image = plain.dropFirst(4 + length)
        return (Data(plain.dropFirst(4).prefix(length)), image.isEmpty ? nil : Data(image))
    }
}

/// Holds a server on the local network to the certificate of the paired host.
final class LANTrust: NSObject, URLSessionTaskDelegate {
    private let host: String
    init(host: String) { self.host = host }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = challenge.protectionSpace.serverTrust else { return completionHandler(.performDefaultHandling, nil) }
        if Self.accepts(trust, host: host) { completionHandler(.useCredential, URLCredential(trust: trust)) }
        else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }

    static func accepts(_ trust: SecTrust, host: String) -> Bool {
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
        return SecTrustEvaluateWithError(trust, nil)
    }
}

struct SyncClient {
    /// The server takes no more than this.
    private static let recordLimit = 32 << 20
    /// Leaves room under the server's 32 MB for the text around an image.
    static let imageLimit = 30_000_000

    /// Photos of an Android phone's camera roll have ids of their own, of UUID
    /// version 8, so that devices that do not show them need not download them.
    static func isPhoto(_ id: String) -> Bool { Array(id)[14] == "8" }

    struct Change: Decodable {
        let id: String
        let seq: Int
        /// nil for a deleted record.
        let size: Int?
        let blob: Data?
    }

    struct Changes: Decodable {
        let epoch: String
        let seq: Int
        let more: Bool
        let items: [Change]
    }

    let pairing: SyncPairing
    var session = URLSession(configuration: .ephemeral)

    private func call(_ method: String, _ path: String, body: Data? = nil, wait: Int = 0) async throws -> Data {
        do { return try await call(method, path, body: body, wait: wait, at: pairing.url) }
        catch let error as URLError where error.code != .cancelled {
            guard let lan = pairing.lanURL, let host = pairing.url.host else { throw error }
            do { return try await call(method, path, body: body, wait: wait, at: lan, delegate: LANTrust(host: host)) }
            catch is URLError { try Task.checkCancellation(); throw error }
        }
    }

    private func call(_ method: String, _ path: String, body: Data?, wait: Int, at server: URL,
                      delegate: URLSessionTaskDelegate? = nil) async throws -> Data {
        let base = server.absoluteString
        guard let url = URL(string: (base.hasSuffix("/") ? String(base.dropLast()) : base) + path) else { throw SyncError.badRecord }
        var request = URLRequest(url: url, timeoutInterval: TimeInterval(wait + 15))
        request.httpMethod = method
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = if let body {
            try await session.upload(for: request, from: body, delegate: delegate)
        } else {
            try await session.data(for: request, delegate: delegate)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw SyncError.status(status) }
        return data
    }

    func changes(since: Int, wait: Int) async throws -> Changes {
        let page = try JSONDecoder().decode(Changes.self, from: await call("GET", "/changes?since=\(since)&wait=\(wait)", wait: wait))
        // The ids name files on the devices, and the server is not trusted.
        guard page.items.allSatisfy({ UUID(uuidString: $0.id) != nil }) else { throw SyncError.badRecord }
        return page
    }

    /// The clip a change carries, or nil when it was deleted, also when that
    /// happened after the change was listed.
    func read(_ change: Change) async throws -> (json: Data, clip: SyncClip, image: Data?)? {
        guard change.size != nil else { return nil }
        let blob: Data
        do { blob = if let inline = change.blob { inline } else { try await call("GET", "/r/\(change.id)") } }
        catch SyncError.status(404) { return nil }
        let (json, image) = try pairing.open(blob, id: change.id)
        return (json, try JSONDecoder().decode(SyncClip.self, from: json), image)
    }

    func put(_ clip: SyncClip, image: Data?, id: String) async throws {
        let blob = try pairing.seal(clip.json(), image: image, id: id)
        // Said here, because a server that stops reading looks like a lost connection.
        guard blob.count <= Self.recordLimit else { throw SyncError.status(413) }
        _ = try await call("PUT", "/r/\(id)", body: blob)
    }

    func delete(id: String) async throws { _ = try await call("DELETE", "/r/\(id)") }
}

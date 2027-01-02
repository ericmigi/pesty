import CryptoKit
import XCTest
@testable import Pesty

@MainActor
final class DeviceSyncTests: XCTestCase {
    private let link = "pesty://pair?url=https://sync.example&key=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

    /// The same bytes are checked by the Android tests.
    static let vector = "AAECAwQFBgcICQoLXXUWcNZunaxzhI/w+x+B/izRM7b+hp3GzV9CsT+2DUMw0HfX47cOmipesZpuL+Z7aMvLOvYjkK8A9omMqsI="

    func testRecordFormatMatchesTheOtherApps() throws {
        let pairing = try XCTUnwrap(SyncPairing(link: XCTUnwrap(URL(string: link))))
        XCTAssertEqual(pairing.link.absoluteString, link)
        XCTAssertEqual(pairing.lanURL?.absoluteString, "https://sync.local:8443")
        XCTAssertEqual(pairing.token, "a5b70e8ce7e7b6a7b2820103778e03da8954637a50fa66f434c4266bef588e2a")
        let id = "00000000-0000-0000-0000-000000000001"
        let json = Data(#"{"created":1,"text":"é","type":"text"}"#.utf8)
        let nonce = try AES.GCM.Nonce(data: Data(0..<12))
        let blob = try pairing.seal(json, image: Data([1, 2, 3]), id: id, nonce: nonce)
        XCTAssertEqual(blob.base64EncodedString(), Self.vector)
        let opened = try pairing.open(blob, id: id)
        XCTAssertEqual(opened.json, json)
        XCTAssertEqual(opened.image, Data([1, 2, 3]))
        XCTAssertThrowsError(try pairing.open(blob, id: "00000000-0000-0000-0000-000000000002"))
        XCTAssertEqual(try JSONDecoder().decode(SyncClip.self, from: json).json(), json)
    }

    func testLocalServerNeedsTheCertificateOfThePairedHost() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("cert")
        let openssl = Process()
        openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        openssl.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "30", "-subj", "/CN=sync.example",
                             "-addext", "subjectAltName=DNS:sync.example", "-addext", "extendedKeyUsage=serverAuth",
                             "-outform", "DER", "-keyout", folder.appendingPathComponent("key").path, "-out", file.path]
        openssl.standardError = FileHandle.nullDevice
        try openssl.run()
        openssl.waitUntilExit()
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, Data(contentsOf: file) as CFData))
        func trust(anchored: Bool) throws -> SecTrust {
            var trust: SecTrust?
            SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust)
            if anchored { SecTrustSetAnchorCertificates(trust!, [certificate] as CFArray) }
            return try XCTUnwrap(trust)
        }
        XCTAssertTrue(LANTrust.accepts(try trust(anchored: true), host: "sync.example"))
        XCTAssertFalse(LANTrust.accepts(try trust(anchored: true), host: "sync.local"))
        XCTAssertFalse(LANTrust.accepts(try trust(anchored: false), host: "sync.example"))
    }

    func testLinksToPlainHTTPOrWithoutAKeyAreRefused() {
        for bad in ["pesty://pair?url=http://a.example&key=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                    "pesty://pair?url=ftp://127.0.0.1&key=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                    "pesty://pair?url=https://a@b.example&key=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                    "pesty://pair?url=https://a.example&key=AAEC", "pesty://pair?url=https://a.example"] {
            XCTAssertNil(SyncPairing(link: URL(string: bad)!), bad)
        }
    }

    // MARK: Against the real server

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PestySync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func startServer() async throws -> SyncClient {
        let port = Int.random(in: 20_000..<60_000)
        let text = link.replacingOccurrences(of: "https://sync.example", with: "http://127.0.0.1:\(port)")
        let pairing = try XCTUnwrap(SyncPairing(link: XCTUnwrap(URL(string: text))))
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("server/pesty_sync.py").path]
        server.environment = [
            "PORT": "\(port)", "PESTY_DB": try temporaryDirectory().appendingPathComponent("db").path,
            "PESTY_TOKEN_SHA256": SHA256.hash(data: Data(pairing.token.utf8)).map { String(format: "%02x", $0) }.joined(),
        ]
        try server.run()
        addTeardownBlock { server.terminate() }
        let client = SyncClient(pairing: pairing)
        for _ in 0..<100 {
            if (try? await client.changes(since: 0, wait: 0)) != nil { return client }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw XCTSkip("the sync server did not start")
    }

    private func wait(_ what: String, until done: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("timed out: \(what)")
    }

    private func records(_ client: SyncClient) async throws -> [String: (clip: SyncClip, image: Data?)] {
        var result: [String: (clip: SyncClip, image: Data?)] = [:]
        for change in try await client.changes(since: 0, wait: 0).items {
            if let record = try await client.read(change) { result[change.id] = (record.clip, record.image) }
        }
        return result
    }

    func testSyncsNewClipsBothWays() async throws {
        let client = try await startServer()
        let store = ClipboardStore(baseDirectory: try temporaryDirectory())
        let old = ClipItem(type: .text, text: "before pairing", createdAt: .now.addingTimeInterval(-60))
        store.addCaptured(old)
        let sync = DeviceSync(store: store)
        try sync.pair(client.pairing)
        defer { sync.stop() }

        // Only what is copied after pairing leaves this Mac.
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))
        let text = ClipItem(type: .text, text: "new")
        let image = ClipItem(type: .image, imageFileName: store.storeImageData(png), imageHash: "hash")
        store.addCaptured(text)
        store.addCaptured(image)
        try await wait("uploads") { try await records(client).count == 2 }
        var found = try await records(client)
        XCTAssertEqual(found[text.id.uuidString]?.clip.text, "new")
        XCTAssertEqual(found[image.id.uuidString]?.image, png)

        // A clip from another device lands in history and is not sent back changed.
        let remote = UUID()
        try await client.put(SyncClip(type: "text", text: "from the iPad", created: Int64(Date().timeIntervalSince1970 * 1000)),
                             image: nil, id: remote.uuidString)
        try await wait("download") { store.history.contains { $0.id == remote } }
        let seq = try await client.changes(since: 0, wait: 0).seq
        try await Task.sleep(for: .seconds(1.5))
        let later = try await client.changes(since: 0, wait: 0).seq
        XCTAssertEqual(later, seq)

        // Deletes travel both ways and leave other clips alone.
        try await client.delete(id: remote.uuidString)
        try await wait("remote delete") { !store.history.contains { $0.id == remote } }
        store.delete(text)
        try await wait("local delete") { try await records(client).count == 1 }

        // Pinning uploads the pinned copy with its board.
        let board = store.addPinboard(name: "Board")
        store.saveToPinboard(image, boardID: board.id)
        try await wait("pin") { try await records(client).values.contains { $0.clip.board?.name == "Board" } }
        found = try await records(client)
        XCTAssertEqual(found.count, 2)
        XCTAssertTrue(store.history.contains { $0.id == old.id })

        // A restart keeps what was synced and does not upload it again.
        sync.stop()
        let before = try await client.changes(since: 0, wait: 0).seq
        let restarted = DeviceSync(store: store)
        restarted.start()
        defer { restarted.stop() }
        XCTAssertNotNil(restarted.pairing)
        try await Task.sleep(for: .seconds(1.5))
        let after = try await client.changes(since: 0, wait: 0).seq
        XCTAssertEqual(after, before)
    }

    private func isOnServer(_ id: UUID, _ client: SyncClient) async throws -> Bool {
        try await records(client)[id.uuidString] != nil
    }

    func testUndoneDeletesIgnoredAppsAndHugeClips() async throws {
        let client = try await startServer()
        let store = ClipboardStore(baseDirectory: try temporaryDirectory())
        let sync = DeviceSync(store: store)
        try sync.pair(client.pairing)
        defer { sync.stop() }

        // A clip that Undo brings back survives this Mac's own delete.
        let clip = ClipItem(type: .text, text: "undone")
        store.addCaptured(clip)
        try await wait("upload") { try await isOnServer(clip.id, client) }
        store.delete(clip)
        try await wait("delete") { try await !isOnServer(clip.id, client) }
        XCTAssertTrue(store.undoLastDelete())
        try await wait("upload after undo") { try await isOnServer(clip.id, client) }
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(store.history.contains { $0.id == clip.id })

        // What an ignored app copied elsewhere stays out of here and on the server.
        Settings.shared.addIgnoredSourceApp("com.example.ignored")
        defer { Settings.shared.removeIgnoredSourceApp("com.example.ignored") }
        let ignored = UUID()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await client.put(SyncClip(type: "text", text: "ignored", appID: "com.example.ignored", created: now),
                             image: nil, id: ignored.uuidString)

        // One clip that is too big does not hold up the next.
        store.addCaptured(ClipItem(type: .text, text: String(repeating: "x", count: 33 << 20), createdAt: .now))
        let next = ClipItem(type: .text, text: "after the huge one", createdAt: .now.addingTimeInterval(1))
        store.addCaptured(next)
        try await wait("next clip") { try await isOnServer(next.id, client) }
        let kept = try await isOnServer(ignored, client)
        XCTAssertTrue(kept)
        XCTAssertFalse(store.history.contains { $0.id == ignored })
    }

    func testCameraRollPhotosKeepTheirFile() async throws {
        let client = try await startServer()
        let store = ClipboardStore(baseDirectory: try temporaryDirectory())
        let sync = DeviceSync(store: store)
        try sync.pair(client.pairing)
        defer { sync.stop() }
        func jpeg(_ side: Int) throws -> Data {
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 3,
                hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            return try XCTUnwrap(rep.representation(using: .jpeg, properties: [:]))
        }
        func photos() -> [ClipItem] { store.pinboards.first { $0.name == "Camera Roll" }?.items ?? [] }
        func files() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: store.dataDirectory.appendingPathComponent("images"), includingPropertiesForKeys: nil)
        }
        let id = "0A0B0C0D-0001-8002-8003-000000000001"
        let clip = SyncClip(type: "image", app: "Phone", title: "../a.jpg", created: Int64(Date.now.timeIntervalSince1970 * 1000) + 5000)
        let small = try jpeg(8), original = try jpeg(64)

        try await client.put(clip, image: small, id: id)
        try await wait("the small copy") { photos().count == 1 }
        try await client.put(clip, image: original, id: id)
        try await wait("the original") { try files().first.map { try Data(contentsOf: $0) } == original }
        let photo = try XCTUnwrap(photos().first)
        XCTAssertEqual(photos().count, 1)
        XCTAssertEqual(try files().count, 1)
        XCTAssertEqual(photo.cardTitle, "a.jpg")
        XCTAssertEqual(ClipPreviewProvider.imageFileURL(for: photo)?.lastPathComponent, try files().first?.lastPathComponent)
        XCTAssertTrue(store.history.isEmpty)

        // A copy on another pinboard has a file of its own, and stays when the photo goes.
        let board = store.addPinboard(name: "Kept")
        XCTAssertTrue(store.saveToPinboard(photo, boardID: board.id))
        let copy = try XCTUnwrap(store.pinboards.first { $0.id == board.id }?.items.first)
        XCTAssertNotEqual(copy.fileURLs, photo.fileURLs)
        XCTAssertFalse(store.saveToPinboard(photo, boardID: board.id), "the same photo again")
        store.saveNow()
        try await wait("the copy to be sent") { try await self.isOnServer(copy.id, client) }
        let records = try await records(client)
        XCTAssertEqual(records[id]?.clip, clip, "the photo is not sent back")

        let roll = try XCTUnwrap(store.pinboards.first { $0.name == "Camera Roll" })
        store.source = .pinboard(roll.id)
        store.delete(photo, permanently: true)
        store.saveNow()
        try await wait("the photo to leave the server") { try await !self.isOnServer(photo.id, client) }
        XCTAssertEqual(try files().map(\.lastPathComponent), [copy.imageFileName])

        store.addPhoto(small, id: photo.id, name: "b.jpg", app: nil, date: .now.addingTimeInterval(-31 * 86_400))
        XCTAssertTrue(photos().isEmpty)
        XCTAssertEqual(try files().count, 1)
    }

    func testPhotosArriveUpright() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let jpeg = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(jpeg, try XCTUnwrap(context.makeImage()),
                                   [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(jpeg))
        let png = try XCTUnwrap(SyncImage.png(data as Data).flatMap(NSBitmapImageRep.init(data:)))
        XCTAssertEqual([png.pixelsWide, png.pixelsHigh], [20, 40])
    }
}

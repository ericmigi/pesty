import AppKit
import XCTest
@testable import Pesty

@MainActor
final class LinkPreviewTests: XCTestCase {
    private func allows(_ string: String) throws -> Bool {
        LinkPreviewPolicy.allows(try XCTUnwrap(URL(string: string)))
    }

    func testOrdinaryPagesAreAllowed() throws {
        for link in ["https://github.com/momenbasel/pesty",
                     "https://www.heise.de/news/Ein-Artikel-mit-Titel-10123456.html",
                     "https://example.com/author/jane?page=2",
                     "https://developer.apple.com/documentation/linkpresentation"] {
            XCTAssertTrue(try allows(link), link)
        }
    }

    func testLinksThatMayHaveConsequencesAreNeverOpened() throws {
        for link in ["https://example.com/reset/abc",
                     "https://example.com/resetPassword?u=1",
                     "https://example.com/cb?code=123",
                     "https://example.com/x?access_token=1",
                     "https://login.example.com/",
                     "https://accounts.example.com/start",
                     "https://example.com/unsubscribe/42",
                     "https://example.com/verify-email",
                     "https://docs.example.com/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit",
                     "https://bucket.s3.amazonaws.com/a.png?X-Amz-Expires=60",
                     "https://user:pw@example.com/"] {
            XCTAssertFalse(try allows(link), link)
        }
    }

    func testLocalAndUnencryptedAddressesAreNeverOpened() throws {
        for link in ["http://example.com/", "https://localhost/", "https://192.168.1.1/", "https://[::1]/",
                     "https://nas.local/", "https://wiki.corp/", "https://intranet/", "https://example.com:8443/"] {
            XCTAssertFalse(try allows(link), link)
        }
    }

    func testAnOpenedPageCannotLeaveTheWeb() throws {
        func goes(_ string: String, isMainFrame: Bool = true) throws -> Bool {
            LinkPreviewPolicy.allowsNavigation(to: try XCTUnwrap(URL(string: string)),
                                               from: URL(string: "https://opened.example.com/")!, isMainFrame: isMainFrame)
        }
        XCTAssertTrue(try goes("https://accounts.example.com/login"))
        XCTAssertTrue(try goes("about:blank"))
        XCTAssertTrue(try goes("data:text/html,a", isMainFrame: false))
        for link in ["http://example.com/", "https://192.168.1.1/", "https://nas.local/", "data:text/html,a",
                     "file:///etc/hosts", "zoommtg://join", "https://localhost/"] {
            XCTAssertFalse(try goes(link), link)
        }
    }

    func testPrivateLookingLinksLoadOnlyOnRequest() throws {
        func requested(_ text: String) -> String? {
            LinkPreviewPolicy.urlOnRequest(for: ClipItem(type: .link, text: text))?.absoluteString
        }
        let document = "https://docs.example.com/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit"
        XCTAssertNil(LinkPreviewPolicy.url(for: ClipItem(type: .link, text: document)))
        XCTAssertEqual(requested(document), document)
        XCTAssertEqual(requested("http://example.com/a?b=1"), "https://example.com/a?b=1")
        XCTAssertEqual(requested("http://nas.local:8080/"), "http://nas.local:8080/")
        XCTAssertEqual(requested("https://example.com:80/"), "https://example.com:80/")
        XCTAssertNil(requested("mailto:a@example.com"))
        XCTAssertNil(requested("file:///etc/hosts"))

        func goes(_ link: String, from opened: String) -> Bool {
            LinkPreviewPolicy.allowsNavigation(to: URL(string: link)!, from: URL(string: opened)!, isMainFrame: true)
        }
        XCTAssertTrue(goes("http://nas.local:8080/login", from: "http://NAS.local:8080/"))
        XCTAssertTrue(goes("https://nas.local/", from: "http://nas.local/"))
        XCTAssertFalse(goes("http://nas.local/", from: "https://nas.local/"))
        XCTAssertFalse(goes("http://nas.local:9222/", from: "http://nas.local:8080/"))
        XCTAssertFalse(goes("http://router.local/", from: "http://nas.local/"))
    }

    func testAPostIsTitledByItsText() {
        let author = "Jane (@jane)\n12 likes · 3 replies"
        let post = URL(string: "https://x.com/jane/status/1")!, page = URL(string: "https://example.com/status")!
        XCTAssertEqual(LinkPreviewStore.title(author, summary: "Hello\n\nworld", url: post), "Hello world — Jane (@jane)")
        XCTAssertEqual(LinkPreviewStore.title(author, summary: nil, url: post), "Jane (@jane)")
        XCTAssertEqual(LinkPreviewStore.title("Jane on X: “Hi”", summary: "Hi", url: post), "Jane on X: “Hi”")
        XCTAssertEqual(LinkPreviewStore.title("Jane (@jane)", summary: "Bio", url: URL(string: "https://x.com/jane")!), "Jane (@jane)")
        XCTAssertEqual(LinkPreviewStore.title(" A page ", summary: "About it", url: page), "A page")
        XCTAssertNil(LinkPreviewStore.title(" ", summary: nil, url: page))
    }

    private func makeStore(_ previews: [String: LinkPreview]) throws -> (LinkPreviewStore, URL, () -> [String: LinkPreview]) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pesty-links-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var saved = previews
        return (LinkPreviewStore(directory: directory, previews: previews) { saved = $0 }, directory, { saved })
    }

    func testPreviewsShowOnlyWhileTurnedOnAndGoWithTheirClip() throws {
        let item = ClipItem(type: .link, text: "https://example.com/a")
        let (store, directory, saved) = try makeStore([
            "https://example.com/a": LinkPreview(title: "A", imageFileName: "a.jpg"),
            "https://example.com/b": LinkPreview(title: "B")
        ])
        let file = directory.appendingPathComponent("a.jpg")
        try Data([1]).write(to: file)

        XCTAssertNil(store.preview(for: item))
        store.enable()
        XCTAssertEqual(store.preview(for: item)?.title, "A")

        store.retain(["https://example.com/a"])
        XCTAssertEqual(Set(saved().keys), ["https://example.com/a"])
        store.retain([])
        XCTAssertTrue(saved().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTurningPreviewsOffRemovesEverything() throws {
        let (store, directory, saved) = try makeStore(["https://example.com/a": LinkPreview(title: "A")])
        store.enable()
        store.disableAndClear()
        XCTAssertTrue(saved().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testPicturesAreScaledDown() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2000, pixelsHigh: 1000,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let small = try XCTUnwrap(LinkPreviewStore.downsample(png).flatMap(NSBitmapImageRep.init(data:)))
        XCTAssertEqual(small.pixelsWide, 640)
        XCTAssertEqual(small.pixelsHigh, 320)
        XCTAssertNil(LinkPreviewStore.downsample(Data("no image".utf8)))
        XCTAssertNil(LinkPreviewStore.downsample(png, minPixels: small.pixelsWide + small.pixelsHigh))
        XCTAssertNotNil(LinkPreviewStore.downsample(png, minPixels: 1))
    }
}

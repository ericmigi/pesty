import XCTest
@testable import Pesty

@MainActor
final class SearchTests: XCTestCase {
    private var dir: URL!
    private var store: ClipboardStore!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = ClipboardStore(baseDirectory: dir)
        let number = ClipItem(type: .text, text: "12-3456789", customTitle: "Company EIN")
        let board = Pinboard(name: "Useful", items: [number, ClipItem(type: .text, text: "other")])
        store.importLibrary(history: [ClipItem(type: .text, text: "eink GRÜSSE"),
                                      ClipItem(type: .text, text: "12-3456789"),
                                      ClipItem(type: .text, text: "unrelated")], pinboards: [board])
    }

    override func tearDown() async throws {
        store = nil
        try FileManager.default.removeItem(at: dir)
    }

    private func search(_ query: String) -> [String?] {
        store.searchText = query
        return store.visibleItems.map(\.text)
    }

    func testHistorySearchFindsPinnedClipsByTitleAndShowsTheirContentOnce() {
        XCTAssertEqual(search("ein"), ["12-3456789", "eink GRÜSSE"])
        XCTAssertEqual(store.visibleItems.first?.cardTitle, "Company EIN")
        XCTAssertEqual(search("3456"), ["12-3456789"])
        XCTAssertEqual(search("gr\u{75}\u{308}sse"), ["eink GRÜSSE"])
        XCTAssertEqual(search("  "), store.history.map(\.text))
        XCTAssertEqual(search("").count, 3)
        store.source = .pinboard(store.pinboards[0].id)
        XCTAssertEqual(search("eink"), [])
    }

    func testResultsFollowEveryChange() throws {
        XCTAssertEqual(search("fresh"), [])
        store.addCaptured(ClipItem(type: .text, text: "fresh"))
        XCTAssertEqual(search("fresh"), ["fresh"])
        let clip = try XCTUnwrap(store.visibleItems.first)
        store.setTitle("renamed", for: clip)
        XCTAssertEqual(search("renamed"), ["fresh"])
        store.updateTextContent("stale", for: try XCTUnwrap(store.visibleItems.first))
        XCTAssertEqual(search("fresh"), [])
        store.typeFilter = .link
        XCTAssertEqual(search("stale"), [])
    }

    /// Libraries from older versions can hold one id in history and a pinboard.
    func testDeletingAResultRemovesTheCopyThatIsShown() throws {
        let clip = ClipItem(type: .text, text: "legacy")
        store.importLibrary(history: [clip], pinboards: [Pinboard(name: "A", items: [clip]), Pinboard(name: "B", items: [clip])])
        XCTAssertEqual(search("legacy"), ["legacy"])
        store.delete(clip)
        XCTAssertEqual(store.pinboards.map(\.items.count), [2, 0, 1])
        XCTAssertTrue(store.history.contains { $0.id == clip.id })
        _ = search("")
        store.delete(clip)
        XCTAssertEqual(store.pinboards.map(\.items.count), [2, 0, 1])
        XCTAssertFalse(store.history.contains { $0.id == clip.id })
    }

    func testPinnedResultCanBeDeletedAndRestored() throws {
        _ = search("ein")
        store.delete(try XCTUnwrap(store.visibleItems.first))
        XCTAssertEqual(store.pinboards[0].items.map(\.text), ["other"])
        XCTAssertEqual(store.history.count, 3)
        XCTAssertTrue(store.undoLastDelete())
        XCTAssertEqual(store.pinboards[0].items.map(\.text), ["12-3456789", "other"])
    }
}

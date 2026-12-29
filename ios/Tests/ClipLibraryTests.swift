import XCTest
@testable import Pesty

/// Runs against a server: start `server/pesty_sync.py` and pass its pairing
/// link as TEST_RUNNER_PESTY_LINK to xcodebuild.
@MainActor
final class ClipLibraryTests: XCTestCase {
    func testSyncsClipsWithTheServer() async throws {
        let link = try XCTUnwrap(URL(string: XCTUnwrapOrSkip(ProcessInfo.processInfo.environment["PESTY_LINK"])))
        let pairing = try XCTUnwrap(SyncPairing(link: link))
        let client = SyncClient(pairing: pairing)
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let library = ClipLibrary(directory: directory, pairing: pairing)

        let remote = UUID().uuidString
        try await client.put(SyncClip(type: "text", text: "from the Mac", created: 2), image: Data([1, 2]), id: remote)
        try await library.pull(client, wait: 0)
        XCTAssertEqual(library.entries.first { $0.id == remote }?.clip.text, "from the Mac")
        XCTAssertEqual(try Data(contentsOf: library.imageURL(remote)), Data([1, 2]))

        library.add(try XCTUnwrap(IncomingClip(text: "https://example.com/a")))
        let mine = try XCTUnwrap(library.entries.first)
        XCTAssertEqual(mine.clip.type, "link")
        for _ in 0..<50 where library.entries.contains(where: \.unsent) { try await Task.sleep(for: .milliseconds(50)) }
        let sent = try await client.changes(since: 0, wait: 0).items.first { $0.id == mine.id }
        XCTAssertNotNil(sent?.size)

        library.delete(try XCTUnwrap(library.entries.first { $0.id == mine.id }))
        try await client.delete(id: remote)
        try await library.pull(client, wait: 0)
        XCTAssertFalse(library.entries.contains { $0.id == remote || $0.id == mine.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.imageURL(remote).path))
        XCTAssertEqual(ClipLibrary(directory: directory, pairing: pairing).entries, library.entries)
        for _ in 0..<50 {
            if try await client.changes(since: 0, wait: 0).items.first(where: { $0.id == mine.id })?.size == nil { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("the delete was not sent")
    }

    private func XCTUnwrapOrSkip(_ value: String?) throws -> String {
        guard let value else { throw XCTSkip("no server") }
        return value
    }
}

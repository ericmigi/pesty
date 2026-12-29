#if !MAS
import XCTest
import SQLite3
@testable import Pesty

final class PasteImporterTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    private func plist(_ text: String) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: [["dataByType": ["public.utf8-plain-text": Data(text.utf8)]]],
            format: .binary, options: 0)
    }

    private func json(_ text: String) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: [["dataByType": ["public.utf8-plain-text": Data(text.utf8).base64EncodedString()]]])
    }

    func testDecodesEveryPayloadFormInlineAndExternal() throws {
        let text = "Grüße 👋\nabcd"
        let payloads = [try plist(text), try json(text),
                        try (json(text) as NSData).compressed(using: .zlib) as Data,
                        try (plist(text) as NSData).compressed(using: .lzfse) as Data]
        for payload in payloads {
            XCTAssertEqual(PasteImporter.decode(Data([1]) + payload, externalData: dir)?.text, text)
            let id = UUID().uuidString
            try payload.write(to: dir.appendingPathComponent(id))
            XCTAssertEqual(PasteImporter.decode(Data([2]) + Data(id.utf8) + Data([0]), externalData: dir)?.text, text)
        }
        let link = Data(#"[{"dataByType":{"public.url":"aHR0cHM6Ly9hLmI="}}]"#.utf8)
        XCTAssertEqual(PasteImporter.decode(Data([1]) + link, externalData: dir)?.text, "https://a.b")
        XCTAssertNil(PasteImporter.decode(Data([2]) + Data("../secret".utf8) + Data([0]), externalData: dir))
        XCTAssertNil(PasteImporter.decode(Data([1, 9, 9, 9]), externalData: dir))
        XCTAssertNil(PasteImporter.decode(Data(), externalData: dir))
    }

    @MainActor
    func testReadsTextAndPinboardsAndMergesOnce() throws {
        let url = dir.appendingPathComponent("db.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        func hex(_ text: String) throws -> String {
            "x'01" + (try plist(text)).map { String(format: "%02x", $0) }.joined() + "'"
        }
        // Recent, so a time limit set on this Mac does not trim them.
        let now = Date().timeIntervalSinceReferenceDate.rounded(.down) - 100
        let sql = """
            CREATE TABLE ZLISTENTITY (Z_PK INTEGER, ZRAWTYPE INTEGER, ZNAME TEXT, ZRAWATTRIBUTES BLOB);
            CREATE TABLE ZLISTMETADATAENTITY (ZLIST INTEGER, ZINDEX INTEGER);
            CREATE TABLE ZAPPLICATIONENTITY (Z_PK INTEGER, ZBUNDLEIDENTIFIER TEXT, ZNAME TEXT);
            CREATE TABLE ZITEMDATAENTITY (Z_PK INTEGER, ZRAWPASTEBOARDITEMS BLOB);
            CREATE TABLE ZITEMENTITY (ZRAWTYPE INTEGER, ZLIST INTEGER, ZTIMESTAMP REAL, ZTITLE TEXT,
                ZDATA INTEGER, ZSOURCEAPPLICATION INTEGER, ZDISPLAYORDERINPINBOARD INTEGER);
            INSERT INTO ZLISTENTITY VALUES (1, 1, 'Clipboard', NULL), (7, 2, 'Useful', '{"colorCode":4293940557}');
            INSERT INTO ZLISTMETADATAENTITY VALUES (7, 1);
            INSERT INTO ZAPPLICATIONENTITY VALUES (1, 'com.example.app', 'Example');
            INSERT INTO ZITEMDATAENTITY VALUES (1, \(try hex("same"))), (2, \(try hex("https://example.com"))),
                (3, x'0100'), (4, \(try hex("second"))), (5, \(try hex("first")));
            INSERT INTO ZITEMENTITY VALUES (5, NULL, \(now + 10), NULL, 1, 1, 0), (5, NULL, \(now + 30), NULL, 1, 1, 0),
                (4, NULL, \(now + 20), 'Title', 2, 1, 0), (1, NULL, \(now + 40), NULL, 3, 1, 0), (5, NULL, \(now + 50), NULL, 3, 1, 0),
                (5, 7, \(now + 5), NULL, 4, 1, 2), (5, 7, \(now + 1), NULL, 5, 1, 1);
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        sqlite3_close(db)

        let library = try PasteImporter.read(url)
        XCTAssertEqual(library.clipCount, 5)
        XCTAssertEqual(library.skipped, 1)
        XCTAssertEqual(library.failed, 1)

        let store = ClipboardStore(baseDirectory: dir.appendingPathComponent("store"))
        XCTAssertEqual(store.importLibrary(history: library.history, pinboards: library.pinboards), 4)
        XCTAssertEqual(store.history.map(\.text), ["same", "https://example.com"])
        XCTAssertEqual(store.history[0].createdAt, Date(timeIntervalSinceReferenceDate: now + 30))
        XCTAssertEqual(store.history[1].type, .link)
        XCTAssertEqual(store.history[1].customTitle, "Title")
        XCTAssertEqual(store.history[0].sourceAppName, "Example")
        XCTAssertEqual(store.pinboards.map(\.name), ["Useful"])
        XCTAssertEqual(store.pinboards[0].colorHex, "#F0554D")
        XCTAssertEqual(store.pinboards[0].items.map(\.text), ["first", "second"])
        XCTAssertEqual(store.importLibrary(history: library.history, pinboards: library.pinboards), 0)
    }
}
#endif

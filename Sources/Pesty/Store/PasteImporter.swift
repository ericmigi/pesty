#if !MAS
import AppKit
import SQLite3

/// Reads text clips and pinboards from the Paste app's local Core Data store.
/// The database is opened read-only; images and files are left out.
enum PasteImporter {
    struct Library {
        var history: [ClipItem] = []
        var pinboards: [Pinboard] = []
        /// Image, file and unsupported clips.
        var skipped = 0
        /// Text clips whose content could not be decoded.
        var failed = 0

        var clipCount: Int { history.count + pinboards.reduce(0) { $0 + $1.items.count } }
    }

    struct ImportError: LocalizedError {
        let errorDescription: String?
    }

    /// Paste's own codes for clips whose content is text: colors (stored as
    /// their hex code), links and plain or rich text.
    private static let textTypes: Set<Int32> = [2, 4, 5]

    /// Whether to offer the import, without looking into another app's data:
    /// that can make macOS ask for permission, so it waits for the click.
    static var isPasteInstalled: Bool {
        ["com.wiheads.paste-setapp", "com.wiheads.paste"].contains {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        }
    }

    /// The Setapp build is not sandboxed; the App Store build keeps the same
    /// database in its container.
    static var databaseURL: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["Library/Application Support/com.wiheads.paste-setapp/db.sqlite",
                "Library/Containers/com.wiheads.paste/Data/Library/Application Support/Paste/db.sqlite"]
            .map(home.appendingPathComponent)
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func read(_ url: URL) throws -> Library {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw error(db) }
        sqlite3_busy_timeout(db, 5000)

        var library = Library()
        var boardIndex: [Int64: Int] = [:]
        try query(db, """
            SELECT l.Z_PK, l.ZNAME, l.ZRAWATTRIBUTES FROM ZLISTENTITY l
            LEFT JOIN ZLISTMETADATAENTITY m ON m.ZLIST = l.Z_PK
            WHERE l.ZRAWTYPE = 2 GROUP BY l.Z_PK ORDER BY MIN(m.ZINDEX)
            """) { row in
            let key = sqlite3_column_int64(row, 0)
            let attributes = data(row, 2).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let color = (attributes?["colorCode"] as? Int).map { String(format: "#%06X", $0 & 0xFFFFFF) }
                ?? PinboardColor.suggested(for: library.pinboards).rawValue
            let name = (string(row, 1) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            boardIndex[key] = library.pinboards.count
            library.pinboards.append(Pinboard(name: name.isEmpty ? "Pinboard" : name, colorHex: color))
        }

        let external = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent)_SUPPORT/_EXTERNAL_DATA")
        // The join leaves out the content of images and files, which can be large.
        try query(db, """
            SELECT i.ZRAWTYPE, i.ZLIST, i.ZTIMESTAMP, i.ZTITLE, a.ZBUNDLEIDENTIFIER, a.ZNAME, d.ZRAWPASTEBOARDITEMS
            FROM ZITEMENTITY i
            LEFT JOIN ZITEMDATAENTITY d ON d.Z_PK = i.ZDATA AND i.ZRAWTYPE IN (2, 4, 5)
            LEFT JOIN ZAPPLICATIONENTITY a ON a.Z_PK = i.ZSOURCEAPPLICATION
            ORDER BY i.ZDISPLAYORDERINPINBOARD, i.ZTIMESTAMP DESC
            """) { row in
            guard textTypes.contains(sqlite3_column_int(row, 0)) else { library.skipped += 1; return }
            guard let blob = data(row, 6),
                  let content = decode(blob, externalData: external) else { library.failed += 1; return }
            let link = ClipboardStore.isWebLink(content.text)
            let item = ClipItem(type: content.rtf != nil ? .richText : (link ? .link : .text),
                                text: content.text,
                                rtfData: content.rtf,
                                sourceBundleID: string(row, 4),
                                sourceAppName: string(row, 5),
                                customTitle: string(row, 3),
                                createdAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 2)))
            if let board = boardIndex[sqlite3_column_int64(row, 1)] {
                library.pinboards[board].items.append(item)
            } else {
                library.history.append(item)
            }
        }
        return library
    }

    /// Core Data prefixes the blob with 1 when it is stored inline, or with 2
    /// when the rest names a file. The payload is a property list with raw data
    /// or JSON with Base64 data, and either may be compressed.
    static func decode(_ blob: Data, externalData: URL) -> (text: String, rtf: Data?)? {
        var payload = Data(blob.dropFirst())
        switch blob.first {
        case 1: break
        case 2:
            guard let id = UUID(uuidString: String(decoding: payload.prefix { $0 != 0 }, as: UTF8.self)),
                  let file = try? Data(contentsOf: externalData.appendingPathComponent(id.uuidString))
            else { return nil }
            payload = file
        default: return nil
        }
        let plist = Data("bplist00".utf8)
        if !payload.starts(with: plist), payload.first != UInt8(ascii: "[") {
            let algorithm: NSData.CompressionAlgorithm = payload.starts(with: Data("bvx".utf8)) ? .lzfse : .zlib
            guard let raw = try? (payload as NSData).decompressed(using: algorithm) else { return nil }
            payload = raw as Data
        }
        let object = payload.starts(with: plist)
            ? try? PropertyListSerialization.propertyList(from: payload, format: nil)
            : try? JSONSerialization.jsonObject(with: payload)
        guard let items = object as? [[String: Any]] else { return nil }

        func values(_ type: String) -> [Data] {
            items.compactMap {
                let value = ($0["dataByType"] as? [String: Any])?[type]
                return value as? Data ?? (value as? String).flatMap { Data(base64Encoded: $0) }
            }
        }
        // A few links carry only a URL flavor.
        let plain = values("public.utf8-plain-text")
        let text = (plain.isEmpty ? values("public.url") : plain)
            .compactMap { String(data: $0, encoding: .utf8) }
            .joined(separator: "\n")
        return text.isEmpty ? nil : (text, items.count == 1 ? values("public.rtf").first : nil)
    }

    private static func query(_ db: OpaquePointer?, _ sql: String, row: (OpaquePointer?) -> Void) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw error(db) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: autoreleasepool { row(statement) }
            case SQLITE_DONE: return
            default: throw error(db)
            }
        }
    }

    private static func error(_ db: OpaquePointer?) -> ImportError {
        ImportError(errorDescription: String(cString: sqlite3_errmsg(db)))
    }

    private static func string(_ row: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(row, column).map { String(cString: $0) }
    }

    private static func data(_ row: OpaquePointer?, _ column: Int32) -> Data? {
        sqlite3_column_blob(row, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(row, column))) }
    }
}
#endif

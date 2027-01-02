import AppKit
import CryptoKit
import Observation

/// Syncs clips copied from now on with the iPad and Android apps, through a
/// server that only ever sees encrypted records (`server/pesty_sync.py`).
///
/// `State.pushed` holds the last synced version of every clip the server has.
/// Each store save is compared with it, so edits, pins, deletes and pruning
/// all reach the other devices without a hook of their own.
@Observable
@MainActor
final class DeviceSync {
    static let shared = DeviceSync(store: .shared)

    struct State: Codable {
        /// Clips older than this were there before pairing and stay on this Mac.
        var since: Date
        var epoch = ""
        var seq = 0
        var pushed: [String: String] = [:]
    }

    private(set) var pairing: SyncPairing?
    private(set) var status = ""

    @ObservationIgnored private let store: ClipboardStore
    @ObservationIgnored private var state = State(since: .now)
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var pushRequested = false
    @ObservationIgnored private var pullRequested = false
    /// Stand in for a version in `State.pushed` while the server is being told.
    private static let unknown = "", deleting = "deleting"
    @ObservationIgnored private var encoded: [UUID: (item: ClipItem, board: SyncClip.Board?, version: String)] = [:]

    init(store: ClipboardStore) { self.store = store }

    private var linkFile: URL { store.dataDirectory.appendingPathComponent("sync-link") }
    private var stateFile: URL { store.dataDirectory.appendingPathComponent("sync-state.json") }

    // MARK: Lifecycle

    func start() {
        guard tasks.isEmpty, store.database != nil,
              let text = try? String(contentsOf: linkFile, encoding: .utf8),
              let pairing = URL(string: text).flatMap(SyncPairing.init),
              let data = try? Data(contentsOf: stateFile),
              let saved = try? JSONDecoder().decode(State.self, from: data) else { return }
        state = saved
        keepLinkOutOfBackups()
        run(pairing)
    }

    func pair(_ pairing: SyncPairing) throws {
        stop()
        state = State(since: .now)
        try write(Data(pairing.link.absoluteString.utf8), to: linkFile)
        keepLinkOutOfBackups()
        try saveState()
        run(pairing)
    }

    func unpair() {
        stop()
        try? FileManager.default.removeItem(at: linkFile)
        try? FileManager.default.removeItem(at: stateFile)
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        pairing = nil
    }

    private func run(_ pairing: SyncPairing) {
        self.pairing = pairing
        status = String(localized: "Connecting…")
        pushRequested = true
        pullRequested = true
        let client = SyncClient(pairing: pairing)
        tasks = [
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: .pestyStoreDidSave) {
                    self?.pushRequested = true
                }
            },
            // Only wakes the task below, so that nothing changes the state
            // while an upload or download is under way.
            Task { [weak self] in
                // The first answer comes at once, so the status is soon right.
                var wait = 0
                await self?.repeatedly {
                    guard let self, !self.pullRequested else { return try await Task.sleep(for: .milliseconds(300)) }
                    let now = wait
                    wait = 0
                    let page = try await client.changes(since: self.state.seq, wait: now)
                    try Task.checkCancellation()
                    wait = 45
                    self.status = String(localized: "Sync is on")
                    if !page.items.isEmpty || page.epoch != self.state.epoch { self.pullRequested = true }
                }
            },
            Task { [weak self] in
                // Pulls first, so that the first comparison is against what
                // the server really has.
                var hasPulled = false
                await self?.repeatedly {
                    guard let self else { return }
                    if self.pullRequested {
                        while try await self.pull(client) {}
                        self.pullRequested = false
                        hasPulled = true
                    } else if self.pushRequested, hasPulled {
                        self.pushRequested = false
                        do { try await self.push(client) } catch {
                            self.pushRequested = true
                            // Before another try, or it could bring back a clip deleted elsewhere meanwhile.
                            self.pullRequested = true
                            throw error
                        }
                    } else { try await Task.sleep(for: .milliseconds(300)) }
                }
            },
        ]
    }

    private func repeatedly(_ step: @MainActor () async throws -> Void) async {
        var delay = 1.0
        while !Task.isCancelled {
            do {
                try await step()
                delay = 1
            } catch {
                if Task.isCancelled { return }
                status = if case SyncError.status(401) = error {
                    String(localized: "The sync server does not accept this pairing link")
                } else {
                    String(localized: "Sync server not reachable. Trying again…")
                }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 60)
            }
        }
    }

    // MARK: This Mac -> server

    private struct Upload {
        let clip: SyncClip
        let imageURL: URL?
        let version: String
    }

    private func version(_ json: Data) -> String {
        SHA256.hash(data: json).map { String(format: "%02x", $0) }.joined()
    }

    private func syncClip(_ item: ClipItem, board: SyncClip.Board?) -> SyncClip? {
        var clip = SyncClip(type: item.type.rawValue, text: item.text, rtf: item.rtfData, html: item.htmlData,
                            color: item.colorHex, imageHash: item.imageHash, app: item.sourceAppName,
                            appID: item.sourceBundleID, title: item.customTitle,
                            created: Int64((item.createdAt.timeIntervalSince1970 * 1000).rounded()), board: board)
        if item.type == .file {
            // A path means nothing on another device, but the picture it
            // points at, such as a screenshot, does.
            guard let url = ClipPreviewProvider.imageFileURL(for: item) else { return nil }
            clip.type = ClipType.image.rawValue
            clip.title = item.customTitle ?? url.lastPathComponent
            clip.text = nil
        }
        return clip
    }

    private func imageURL(_ item: ClipItem) -> URL? {
        item.type == .image ? store.imageURL(for: item) : ClipPreviewProvider.imageFileURL(for: item)
    }

    /// Everything the server should have, by record id.
    private func desired() -> [String: (item: ClipItem, board: SyncClip.Board?, version: String)] {
        var result: [String: (item: ClipItem, board: SyncClip.Board?, version: String)] = [:]
        var kept: [UUID: (item: ClipItem, board: SyncClip.Board?, version: String)] = [:]
        func add(_ items: [ClipItem], board: SyncClip.Board?) {
            for item in items where item.createdAt >= state.since && kept[item.id] == nil {
                if let known = encoded[item.id], known.item == item, known.board == board {
                    kept[item.id] = known
                } else if let json = try? syncClip(item, board: board)?.json() {
                    kept[item.id] = (item, board, version(json))
                } else { continue }
                result[item.id.uuidString] = kept[item.id]
            }
        }
        for board in store.pinboards {
            add(board.items, board: .init(id: board.id.uuidString, name: board.name, color: board.colorHex))
        }
        add(store.history, board: nil)
        encoded = kept
        return result
    }

    private func push(_ client: SyncClient) async throws {
        let desired = desired()
        for (id, entry) in desired.sorted(by: { $0.value.item.createdAt < $1.value.item.createdAt })
        where state.pushed[id] != entry.version && !SyncClient.isPhoto(id) {
            try Task.checkCancellation()
            guard let clip = syncClip(entry.item, board: entry.board) else { continue }
            var image: Data?
            if clip.type == ClipType.image.rawValue {
                let url = imageURL(entry.item)
                image = await Task.detached { url.flatMap(SyncImage.outgoing) }.value
                try Task.checkCancellation()
                // Gone or too big: nothing to show elsewhere, now or later.
                if image == nil {
                    state.pushed[id] = entry.version
                    continue
                }
            }
            // Deleted while the uploads before it were running.
            guard holds(entry.item.id) else { continue }
            // If the answer is lost, the server may have it all the same.
            state.pushed[id] = Self.unknown
            do { try await client.put(clip, image: image, id: id) } catch SyncError.status(413) {}
            try Task.checkCancellation()
            state.pushed[id] = entry.version
            try saveState()
        }
        for id in state.pushed.keys where desired[id] == nil {
            // It may have come back while the uploads above were running.
            if let uuid = UUID(uuidString: id), holds(uuid) { continue }
            state.pushed[id] = Self.deleting
            try await client.delete(id: id)
            try Task.checkCancellation()
            state.pushed[id] = nil
            try saveState()
        }
        try saveState()
    }

    private func holds(_ id: UUID) -> Bool {
        store.history.contains { $0.id == id } || store.pinboards.contains { $0.items.contains { $0.id == id } }
    }

    // MARK: Server -> this Mac

    /// Returns whether there is more.
    private func pull(_ client: SyncClient) async throws -> Bool {
        var page = try await client.changes(since: state.seq, wait: 0)
        if page.epoch != state.epoch {
            if state.seq != 0 { page = try await client.changes(since: 0, wait: 0) }
            try Task.checkCancellation()
            // A new or rebuilt server: it has none of what was pushed before.
            state.epoch = page.epoch
            state.seq = 0
            state.pushed = [:]
            pushRequested = true
        }
        for change in page.items {
            // A record that does not decrypt is not from these devices.
            var record: (json: Data, clip: SyncClip, image: Data?)?
            do { record = try await client.read(change) } catch let error as URLError { throw error }
            catch SyncError.status(let code) { throw SyncError.status(code) } catch { continue }
            if let data = record?.image, !SyncClient.isPhoto(change.id) { record?.image = await Task.detached { SyncImage.png(data) }.value }
            try Task.checkCancellation()
            apply(change.id, record)
        }
        // The clips first: after a crash in between, a clip known here but
        // missing from the store would be taken for a deleted one.
        if !page.items.isEmpty { store.saveNow() }
        state.seq = page.seq
        try saveState()
        return page.more
    }

    private func apply(_ id: String, _ record: (json: Data, clip: SyncClip, image: Data?)?) {
        guard let uuid = UUID(uuidString: id) else { return }
        guard let record else {
            // This Mac's own delete says nothing about a clip that Undo brought back.
            if let known = state.pushed.removeValue(forKey: id), known != Self.deleting {
                store.applyRemoteDeletes(ids: [uuid])
            }
            return
        }
        let clip = record.clip
        if SyncClient.isPhoto(id) {
            if let image = record.image {
                store.addPhoto(image, id: uuid, name: clip.title, app: clip.app, date: max(clip.date, state.since))
            }
            state.pushed[id] = "photo"
            return
        }
        // The other devices add and delete clips but never change one, so a
        // clip this Mac already knows can only be its own upload coming back.
        guard state.pushed[id] == nil, !holds(uuid), let type = ClipType(rawValue: clip.type), type != .file,
              // Left out here, but the other devices keep it.
              !Settings.shared.isIgnoringSourceApp(clip.appID) else { return }
        var item = ClipItem(id: uuid, type: type, text: clip.text, rtfData: clip.rtf, htmlData: clip.html,
                            colorHex: clip.color, sourceBundleID: clip.appID, sourceAppName: clip.app,
                            customTitle: clip.title, createdAt: max(clip.date, state.since))
        if type == .image {
            guard let image = record.image, let name = store.storeImageData(image) else { return }
            item.imageFileName = name
            item.imageHash = version(image)
        }
        store.applyRemote(clips: [(item, container: "history", imageSourceURL: nil)])
        // Recorded as this Mac would upload it. If the store dropped it as a
        // duplicate, the next push deletes the record, leaving one of the two.
        if let json = try? syncClip(item, board: nil)?.json() { state.pushed[id] = self.version(json) }
        pushRequested = true
    }

    // MARK: Files

    /// The link holds the key.
    private func keepLinkOutOfBackups() {
        var url = linkFile
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func saveState() throws { try write(JSONEncoder().encode(state), to: stateFile) }
}

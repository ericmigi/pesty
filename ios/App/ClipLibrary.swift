import Foundation
import Observation

/// The clips on this device and their sync with the server.
@Observable
@MainActor
final class ClipLibrary {
    struct Entry: Codable, Identifiable, Equatable {
        let id: String
        var clip: SyncClip
        /// Made here and not on the server yet.
        var unsent = false
    }

    private struct Saved: Codable {
        var epoch = ""
        var seq = 0
        var entries: [Entry] = []
        var deletes: [String] = []
    }

    private(set) var pairing: SyncPairing?
    private(set) var entries: [Entry] = []
    private(set) var status = ""
    private var saved = Saved()
    private var isSending = false
    /// Deleted here since launch. A page listed before the server knew must not bring them back.
    @ObservationIgnored private var deleted = Set<String>()
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(directory: URL = .applicationSupportDirectory.appending(path: "Pesty"), pairing: SyncPairing? = PairingStore.load()) {
        self.directory = directory
        self.pairing = pairing
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A device backup would carry a readable copy of the clips.
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            self.saved = saved
            entries = saved.entries
        }
    }

    private var file: URL { directory.appending(path: "clips.json") }
    func imageURL(_ id: String) -> URL { directory.appending(path: "\(id).image") }

    var boards: [SyncClip.Board] {
        var seen = Set<String>()
        return entries.compactMap(\.clip.board).filter { seen.insert($0.id).inserted }.sorted { $0.name < $1.name }
    }

    // MARK: Pairing

    func pair(_ pairing: SyncPairing) {
        unpair()
        guard PairingStore.save(pairing) else { status = "The key could not be saved"; return }
        self.pairing = pairing
        start()
    }

    func unpair() {
        stop()
        _ = PairingStore.save(nil)
        pairing = nil
        for entry in entries { try? FileManager.default.removeItem(at: imageURL(entry.id)) }
        saved = Saved()
        entries = []
        save()
    }

    // MARK: Changes made here

    func add(_ incoming: IncomingClip) {
        let id = UUID().uuidString
        if let image = incoming.image {
            do { try write(image, to: imageURL(id)) } catch { status = "The image could not be saved"; return }
        }
        entries.insert(Entry(id: id, clip: incoming.clip, unsent: true), at: 0)
        save()
        Task { await sendChanges() }
    }

    func delete(_ entry: Entry) {
        remove(entry.id)
        // Also when it is unsent: an upload may be on its way.
        saved.deletes.append(entry.id)
        deleted.insert(entry.id)
        save()
        Task { await sendChanges() }
    }

    private func remove(_ id: String) {
        entries.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: imageURL(id))
    }

    // MARK: Sync

    func start() {
        guard loop == nil, let pairing else { return }
        status = "Connecting…"
        let client = SyncClient(pairing: pairing)
        loop = Task { [weak self] in
            var delay = 1.0
            // The first answer comes at once, so the status is soon right.
            var wait = 0
            while !Task.isCancelled {
                do {
                    await self?.sendChanges()
                    try await self?.pull(client, wait: wait)
                    delay = 1
                    wait = 45
                } catch {
                    if Task.isCancelled { return }
                    self?.report(error)
                    wait = 0
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(delay * 2, 30)
                }
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    private func report(_ error: Error) {
        status = if case SyncError.status(401) = error { "This pairing link is no longer valid" }
            else { "Sync server not reachable. Away from home it needs Tailscale." }
    }

    func sendChanges() async {
        guard !isSending, let pairing else { return }
        isSending = true
        defer { isSending = false }
        let client = SyncClient(pairing: pairing)
        do {
            // Looks again after every step: more may have been added meanwhile.
            while true {
                if let entry = entries.last(where: \.unsent) {
                    let url = imageURL(entry.id)
                    let isImage = entry.clip.type == "image"
                    if isImage, !FileManager.default.fileExists(atPath: url.path) { remove(entry.id); save(); continue }
                    let image = isImage ? try Data(contentsOf: url) : nil
                    // One that is too big for the server stays on this device.
                    do { try await client.put(entry.clip, image: image, id: entry.id) } catch SyncError.status(413) {}
                    guard self.pairing == pairing else { return }
                    if let index = entries.firstIndex(where: { $0.id == entry.id }) { entries[index].unsent = false }
                } else if let id = saved.deletes.first {
                    try await client.delete(id: id)
                    guard self.pairing == pairing else { return }
                    saved.deletes.removeAll { $0 == id }
                } else { return }
                save()
            }
        } catch { report(error) }
    }

    func pull(_ client: SyncClient, wait: Int) async throws {
        var page = try await client.changes(since: saved.seq, wait: wait)
        try Task.checkCancellation()
        if page.epoch != saved.epoch {
            if !saved.epoch.isEmpty {
                page = try await client.changes(since: 0, wait: 0)
                try Task.checkCancellation()
                // A rebuilt server: what is worth keeping comes back from the Mac.
                for entry in entries where !entry.unsent { remove(entry.id) }
            }
            saved.epoch = page.epoch
        }
        // The camera roll of a phone is for the Mac.
        for change in page.items where !SyncClient.isPhoto(change.id) {
            let record: (json: Data, clip: SyncClip, image: Data?)?
            do { record = try await client.read(change) } catch let error as URLError { throw error }
            catch SyncError.status(let code) { throw SyncError.status(code) } catch { continue }
            try Task.checkCancellation()
            if deleted.contains(change.id) || saved.deletes.contains(change.id) { continue }
            guard let record else { remove(change.id); continue }
            if let image = record.image { try write(image, to: imageURL(change.id)) }
            entries.removeAll { $0.id == change.id }
            let index = entries.firstIndex { $0.clip.created < record.clip.created } ?? entries.endIndex
            entries.insert(Entry(id: change.id, clip: record.clip), at: index)
        }
        saved.seq = page.seq
        save()
        status = "Up to date"
    }

    // MARK: Files

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // shortcut: rewrites every clip on each change, move to SQLite past some 10,000 clips
    private func save() {
        saved.entries = entries
        do { try write(JSONEncoder().encode(saved), to: file) } catch { status = "Clips could not be saved" }
    }
}

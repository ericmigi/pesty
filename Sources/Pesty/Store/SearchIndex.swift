import Foundation

/// The searchable text of every clip, lowercased once and kept as UTF-8, so a
/// keystroke only has to scan bytes. An entry is replaced as soon as its clip
/// changes.
final class SearchIndex {
    private var entries: [UUID: (item: ClipItem, text: [UInt8])] = [:]

    static func normalized(_ text: String) -> [UInt8] {
        Array(text.lowercased().precomposedStringWithCanonicalMapping.utf8)
    }

    func contains(_ query: [UInt8], in item: ClipItem) -> Bool {
        let text: [UInt8]
        if let entry = entries[item.id], entry.item == item {
            text = entry.text
        } else {
            text = Self.normalized(item.searchableText)
            entries[item.id] = (item, text)
        }
        return memmem(text, text.count, query, query.count) != nil
    }

    /// Adds clips prepared off the main thread.
    func merge(_ other: SearchIndex) {
        entries.merge(other.entries) { current, _ in current }
    }

    /// Forgets the text of deleted clips.
    func retain(_ ids: Set<UUID>) {
        guard entries.contains(where: { !ids.contains($0.key) }) else { return }
        entries = entries.filter { ids.contains($0.key) }
    }
}

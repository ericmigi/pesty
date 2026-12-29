import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(ClipLibrary.self) private var library
    @State private var query = ""
    @State private var boardID: String?
    @State private var copiedID: String?
    @State private var confirmingUnpair = false

    /// The chosen pinboard, or nil once its last clip is gone and it has no chip.
    private var board: String? { library.boards.contains { $0.id == boardID } ? boardID : nil }

    private var shown: [ClipLibrary.Entry] {
        let words = query.split(separator: " ")
        let board = board
        return library.entries.filter { entry in
            (board == nil || entry.clip.board?.id == board)
                && words.allSatisfy { word in
                    [entry.clip.title, entry.clip.text, entry.clip.app, entry.clip.color, entry.clip.board?.name]
                        .contains { $0?.localizedCaseInsensitiveContains(word) == true }
                }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if !library.boards.isEmpty { boardPicker }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 165, maximum: 260), spacing: 14)], spacing: 14) {
                    ForEach(shown) { entry in
                        Button { copy(entry) } label: { ClipCard(entry: entry, copied: copiedID == entry.id) }
                            .buttonStyle(.plain)
                            .accessibilityHint("Copies this clip")
                            .contextMenu { menu(entry) }
                    }
                }
                .padding()
            }
            .overlay {
                if shown.isEmpty {
                    if query.isEmpty {
                        ContentUnavailableView("No clips yet", systemImage: "clipboard",
                                               description: Text("What you copy on your Mac from now on shows up here."))
                    } else { ContentUnavailableView.search(text: query) }
                }
            }
            .searchable(text: $query)
            .navigationTitle("Pesty")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    // The system button reads the clipboard without a permission prompt.
                    PasteButton(supportedContentTypes: [.image, .url, .text]) { providers in
                        Task {
                            for provider in providers {
                                if let clip = await IncomingClip.load(from: provider) { library.add(clip) }
                            }
                        }
                    }
                    .labelStyle(.titleAndIcon)
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button("Unpair", systemImage: "xmark.circle", role: .destructive) { confirmingUnpair = true }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text(library.status).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 6).background(.regularMaterial, in: .capsule)
            }
            .confirmationDialog("Unpair this device?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { library.unpair() }
            } message: { Text("Removes the clips from this device. Your Mac keeps them.") }
            .sensoryFeedback(.success, trigger: copiedID) { $1 != nil }
        }
    }

    private var boardPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                chip("Clipboard", id: nil)
                ForEach(library.boards, id: \.id) { chip($0.name, id: $0.id, color: Color(hex: $0.color)) }
            }
            .padding(.horizontal)
        }
    }

    private func chip(_ name: String, id: String?, color: Color? = nil) -> some View {
        Button { boardID = id } label: {
            HStack(spacing: 6) {
                if let color { Circle().fill(color).frame(width: 9, height: 9) }
                Text(name)
            }
        }
        .buttonStyle(.bordered).buttonBorderShape(.capsule)
        .tint(board == id ? .accentColor : .secondary)
        .accessibilityAddTraits(board == id ? .isSelected : [])
    }

    @ViewBuilder
    private func menu(_ entry: ClipLibrary.Entry) -> some View {
        Button("Copy", systemImage: "doc.on.doc") { copy(entry) }
        if entry.clip.type == "image", let image = UIImage(contentsOfFile: library.imageURL(entry.id).path) {
            ShareLink(item: Image(uiImage: image), preview: SharePreview("Image", image: Image(uiImage: image)))
        } else if let text = entry.clip.text { ShareLink(item: text) }
        if entry.clip.type == "link", let text = entry.clip.text,
           let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
           ["http", "https"].contains(url.scheme?.lowercased()) {
            Link(destination: url) { Label("Open Link", systemImage: "safari") }
        }
        Button("Delete Everywhere", systemImage: "trash", role: .destructive) { library.delete(entry) }
    }

    private func copy(_ entry: ClipLibrary.Entry) {
        let clip = entry.clip
        if clip.type == "image" {
            guard let data = try? Data(contentsOf: library.imageURL(entry.id)) else { return }
            let type: UTType = data.starts(with: [0xFF, 0xD8]) ? .jpeg : .png
            UIPasteboard.general.setData(data, forPasteboardType: type.identifier)
        } else {
            var item: [String: Any] = [UTType.utf8PlainText.identifier: clip.text ?? clip.color ?? ""]
            if let rtf = clip.rtf { item[UTType.rtf.identifier] = rtf }
            if let html = clip.html { item[UTType.html.identifier] = html }
            UIPasteboard.general.setItems([item])
        }
        copiedID = entry.id
        UIAccessibility.post(notification: .announcement, argument: "Copied")
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if copiedID == entry.id { copiedID = nil }
        }
    }
}

struct ClipCard: View {
    let entry: ClipLibrary.Entry
    let copied: Bool
    @Environment(ClipLibrary.self) private var library
    @State private var picture: UIImage?

    private var clip: SyncClip { entry.clip }

    private var name: String {
        if let title = clip.title, !title.isEmpty { return title }
        return ["text": "Text", "richText": "Rich Text", "link": "Link", "image": "Image", "color": "Color"][clip.type] ?? "Clip"
    }

    /// The same app always gets the same color; all are dark enough for white text.
    private var headerColor: Color {
        let hash = (clip.appID ?? clip.app ?? "").utf8.reduce(5381) { ($0 &* 33) &+ Int($1) }
        return Color(hue: Double(abs(hash % 360)) / 360, saturation: 0.6, brightness: 0.45)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text(copied ? "Copied" : name).font(.subheadline.bold())
                Text([clip.app, clip.date.formatted(.relative(presentation: .named))].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
            }
            .lineLimit(1).foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10).background(headerColor)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped()
        }
        .frame(height: 210)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(.rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(copied ? Color.accentColor : .primary.opacity(0.1), lineWidth: copied ? 3 : 1) }
        .contentShape(.rect(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .task(id: entry) {
            guard clip.type == "image" else { return }
            let url = library.imageURL(entry.id)
            picture = await Task.detached { Self.thumbnail(url) }.value
        }
    }

    @ViewBuilder
    private var content: some View {
        if clip.type == "image" {
            if let picture {
                Color.clear.overlay { Image(uiImage: picture).resizable().scaledToFill() }.accessibilityLabel("Image")
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        } else if clip.type == "color" {
            Color(hex: clip.color ?? "").overlay(alignment: .bottomLeading) {
                Text(clip.color ?? "").font(.caption.monospaced()).padding(6).background(.regularMaterial, in: .capsule).padding(8)
            }
        } else {
            // A long clip would be laid out in full just to be cut off.
            Text(String((clip.text ?? "").prefix(600))).font(.footnote).padding(10)
        }
    }

    nonisolated private static func thumbnail(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 700,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

extension Color {
    init(hex: String) {
        let value = UInt32(hex.trimmingCharacters(in: ["#"]).prefix(6), radix: 16) ?? 0x808080
        self.init(red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
}

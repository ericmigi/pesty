import SwiftUI

struct ClipPreviewView: View {
    let item: ClipItem
    /// A link that looks private, once the user asked for its page.
    @State private var requested: URL?

    private var store: ClipboardStore { ClipboardStore.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: item.type.symbol)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(item.type.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayTitle)
                        .font(.headline)
                        .lineLimit(2)
                    Text(item.type.label)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            if ClipPreviewProvider.showsImage(item) {
                // A picture is scaled to the window; only text needs to scroll.
                preview
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if let url = LinkPreviewPolicy.url(for: item) ?? requestedURL {
                Text(url.absoluteString)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                LinkPageView(url: url)
                    .id(url)
            } else {
                ScrollView {
                    preview
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if let url = LinkPreviewPolicy.urlOnRequest(for: item) {
                    HStack {
                        Text("This link looks private, so its page was not loaded.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Load Page") { requested = url }
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 400, minHeight: 260)
    }

    private var requestedURL: URL? {
        requested == LinkPreviewPolicy.urlOnRequest(for: item) ? requested : nil
    }

    @ViewBuilder
    private var preview: some View {
        switch item.type {
        case .image:
            if let image = store.loadImage(for: item) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                unavailable(String(localized: "The original image is no longer available."))
            }
        case .color:
            VStack(alignment: .leading, spacing: 12) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(hex: item.colorHex ?? "#000000") ?? .black)
                    .frame(height: 180)
                Text(item.colorHex ?? String(localized: "Color"))
                    .font(.system(.title3, design: .monospaced))
                    .textSelection(.enabled)
            }
        case .file:
            VStack(alignment: .leading, spacing: 10) {
                if let url = ClipPreviewProvider.imageFileURL(for: item), let image = NSImage(contentsOf: url) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ForEach(item.fileURLs, id: \.self) { value in
                    let url = URL(string: value)
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "doc")
                            .foregroundStyle(.secondary)
                        Text(url?.path ?? value)
                            .textSelection(.enabled)
                    }
                }
            }
        case .text, .richText, .link:
            if let text = item.text, !text.isEmpty {
                Text(text)
                    .font(.system(size: 14))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                unavailable(String(localized: "This clip has no text to preview."))
            }
        }
    }

    private func unavailable(_ message: String) -> some View {
        ContentUnavailableView("Preview Unavailable",
                               systemImage: "eye.slash",
                               description: Text(message))
    }
}

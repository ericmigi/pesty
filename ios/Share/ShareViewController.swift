import UIKit

/// Encrypts what was shared and sends it straight to the sync server, so it
/// reaches the Mac without opening the app.
final class ShareViewController: UIViewController {
    private let label = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        label.text = "Sending to Pesty…"
        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        ])
        Task { await send() }
    }

    private func send() async {
        let message: String
        if let pairing = PairingStore.load() {
            let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
            let client = SyncClient(pairing: pairing)
            var (sent, failed) = (0, 0)
            for provider in items.flatMap({ $0.attachments ?? [] }) {
                guard let incoming = await IncomingClip.load(from: provider) else { failed += 1; continue }
                do {
                    try await client.put(incoming.clip, image: incoming.image, id: UUID().uuidString)
                    sent += 1
                } catch { failed += 1 }
            }
            if failed == 0, sent > 0 {
                message = "Sent"
            } else {
                message = "\(failed) of \(sent + failed) could not be sent. Away from home it needs Tailscale."
            }
        } else {
            message = "Open Pesty and pair it with your Mac first."
        }
        label.text = message
        UIAccessibility.post(notification: .announcement, argument: message)
        try? await Task.sleep(for: .seconds(message == "Sent" ? 0.6 : 3))
        extensionContext?.completeRequest(returningItems: nil)
    }
}

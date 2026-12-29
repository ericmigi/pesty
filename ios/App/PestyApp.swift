import SwiftUI

@main
struct PestyApp: App {
    @State private var library = ClipLibrary()
    @State private var offered: SyncPairing?
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if library.pairing == nil { PairingView(offer: { offered = $0 }) } else { LibraryView() }
            }
            .environment(library)
            .onOpenURL { offered = SyncPairing(link: $0) }
            // Any website can open a pairing link, so it never pairs by itself.
            .alert("Pair with \(offered?.url.absoluteString ?? "")?", isPresented: Binding(
                get: { offered != nil }, set: { if !$0 { offered = nil } }), presenting: offered) { pairing in
                Button("Pair") { library.pair(pairing) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Continue only if you just scanned the code on your own Mac. Clips already in this app are replaced.")
            }
            .onChange(of: phase, initial: true) {
                if phase == .active { library.start() } else if phase == .background { library.stop() }
            }
        }
    }
}

struct PairingView: View {
    let offer: (SyncPairing) -> Void
    @State private var link = ""
    @State private var isInvalid = false

    var body: some View {
        ContentUnavailableView {
            Label("Pair with your Mac", systemImage: "qrcode.viewfinder")
        } description: {
            Text("On your Mac, open Pesty Settings and choose Show pairing code. Then scan it with the Camera app.")
        } actions: {
            HStack {
                SecureField("Or paste the pairing link", text: $link)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                Button("Pair") {
                    let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let pairing = URL(string: text).flatMap(SyncPairing.init) { offer(pairing) } else { isInvalid = true }
                }
                .disabled(link.isEmpty)
            }
            if isInvalid { Text("That is not a Pesty pairing link.").foregroundStyle(.red) }
        }
    }
}

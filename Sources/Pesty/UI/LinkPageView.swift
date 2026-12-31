import SwiftUI
import WebKit

/// The page behind a copied link, in the preview the user asked for. It is
/// opened as a stranger: nothing is shared with a browser or kept afterwards.
struct LinkPageView: View {
    let url: URL
    @State private var shouldLoad = false
    @State private var isLoading = true
    @State private var failure: String?

    var body: some View {
        ZStack {
            if let failure {
                ContentUnavailableView("Preview Unavailable", systemImage: "eye.slash", description: Text(failure))
            } else {
                if shouldLoad {
                    // Blank white until the page arrives.
                    WebPage(url: url, isLoading: $isLoading, failure: $failure).opacity(isLoading ? 0 : 1)
                }
                if isLoading { ProgressView().controlSize(.small) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task {
            // Moving past a link with the arrow keys is not looking at it.
            try? await Task.sleep(for: .milliseconds(300))
            shouldLoad = !Task.isCancelled
        }
    }
}

private struct WebPage: NSViewRepresentable {
    let url: URL
    @Binding var isLoading: Bool
    @Binding var failure: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        // Some sites turn away a web view that does not say it is Safari.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: url, timeoutInterval: 20))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.navigationDelegate = nil
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let page: WebPage
        init(_ page: WebPage) { self.page = page }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let isMainFrame = action.targetFrame?.isMainFrame ?? true
            let allowed = action.request.url.map { LinkPreviewPolicy.allowsNavigation(to: $0, from: page.url, isMainFrame: isMainFrame) }
            decisionHandler(allowed == true ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { page.isLoading = false }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            // Once a page is showing, a link in it that fails changes nothing;
            // nor does a load that another one replaced.
            guard webView.backForwardList.currentItem == nil, !webView.isLoading else { return }
            page.failure = error.localizedDescription
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            page.failure = URLError(.unknown).localizedDescription
        }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
            decisionHandler(.deny)
        }
    }
}

import SwiftUI
import WebKit

/// A native-only surface for OpenVSCode Server. The authenticated endpoint is intentionally kept
/// out of Browser Core, history, clipboard and the external browser. Top-level navigation is
/// locked to the exact loopback origin that the runtime allocated for this workspace session.
struct WorkspaceEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: BrowserAppModel
    let presentation: BrowserAppModel.WorkspaceEditorPresentation

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(presentation.displayName, systemImage: "hammer")
                    .font(.headline)
                Spacer()
                Text("OpenVSCode · localhost")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("隠す") { dismiss() }
                Button("停止", role: .destructive) {
                    Task {
                        await model.stopWorkspaceEditor(presentation.workspaceID)
                        dismiss()
                    }
                }
            }
            .padding(10)
            Divider()
            WorkspaceEditorWebView(endpoint: presentation.endpoint)
        }
        .frame(minWidth: 980, minHeight: 680)
    }
}

private struct WorkspaceEditorWebView: NSViewRepresentable {
    let endpoint: URL

    func makeCoordinator() -> Coordinator { Coordinator(endpoint: endpoint) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.isInspectable = false
        webView.load(URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let allowedScheme: String
        private let allowedHost: String
        private let allowedPort: Int?

        init(endpoint: URL) {
            allowedScheme = endpoint.scheme?.lowercased() ?? "http"
            allowedHost = endpoint.host?.lowercased() ?? "127.0.0.1"
            allowedPort = endpoint.port
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard navigationAction.targetFrame?.isMainFrame != false,
                  let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            let allowed = url.scheme?.lowercased() == allowedScheme
                && url.host?.lowercased() == allowedHost
                && url.port == allowedPort
            decisionHandler(allowed ? .allow : .cancel)
        }
    }
}

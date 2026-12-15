// SPDX-License-Identifier: MIT
import AppKit
import SwiftUI
import WebKit

@MainActor
final class SteamAgreementWindow: NSWindowController, NSWindowDelegate {
    struct Document: Decodable {
        let id: String
        let version: UInt32
        let url: URL

        var isValid: Bool {
            id.wholeMatch(of: #/438100_eula_[0-9]{1,10}/#) != nil && version > 0 &&
                url.scheme == "https" && url.host == "store.steampowered.com" &&
                url.port == nil && url.user == nil && url.password == nil &&
                url.path == "/eula/\(id)" && url.fragment == nil
        }
    }

    private let cancel: () -> Void
    private var previousPolicy: NSApplication.ActivationPolicy?

    init(document: Document, agree: @escaping () -> Void, cancel: @escaping () -> Void,
         failed: @escaping () -> Void) {
        self.cancel = cancel
        let rect = NSRect(x: 0, y: 0, width: 680, height: 560)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "VRChat Terms and Policies"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 460, height: 350)
        window.contentView = NSHostingView(rootView: AgreementView(
            url: document.url, agree: agree, cancel: cancel, failed: failed
        ))
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        let policy = NSApp.activationPolicy()
        if policy != .regular, NSApp.setActivationPolicy(.regular) { previousPolicy = policy }
        window?.makeKeyAndOrderFront(sender)
        NSApp.activate()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancel()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if let previousPolicy {
            NSApp.setActivationPolicy(previousPolicy)
            self.previousPolicy = nil
        }
    }
}

private struct AgreementView: View {
    let url: URL
    let agree: () -> Void
    let cancel: () -> Void
    let failed: () -> Void
    @State private var loaded = false
    @State private var submitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review the agreement to continue.")
                .font(.headline)
            AgreementPage(url: url, loaded: { loaded = true }, failed: failed)
                .overlay {
                    if !loaded { ProgressView("Loading agreement…") }
                }
                .task {
                    do {
                        try await Task.sleep(for: .seconds(30))
                        if !loaded { failed() }
                    } catch { }
                }
            HStack {
                if submitting { ProgressView("Confirming with Steam…").controlSize(.small) }
                Spacer()
                Button("Disagree", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Agree") {
                    submitting = true
                    agree()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!loaded || submitting)
            }
        }
        .padding(22)
    }
}

private struct AgreementPage: NSViewRepresentable {
    let url: URL
    let loaded: () -> Void
    let failed: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(page: self) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url, timeoutInterval: 25))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.page = self
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var page: AgreementPage

        init(page: AgreementPage) { self.page = page }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.request.url == page.url && action.targetFrame?.isMainFrame == true {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, let url = action.request.url,
               url.scheme == "https" {
                NSWorkspace.shared.open(url)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard response.isForMainFrame, let http = response.response as? HTTPURLResponse,
                  http.url == page.url, http.mimeType == "text/html", http.statusCode == 200 else {
                decisionHandler(.cancel)
                page.failed()
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript(
                "Boolean(document.querySelector('#eula_content')?.innerText.trim())",
                in: nil, in: .defaultClient
            ) { [weak self] result in
                guard let self else { return }
                if (try? result.get()) as? Bool == true {
                    self.page.loaded()
                } else {
                    self.page.failed()
                }
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) { page.failed() }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                     withError error: Error) { page.failed() }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { page.failed() }
    }
}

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
        // Open on the desktop in view instead of switching to another one.
        window.collectionBehavior = .moveToActiveSpace
        window.contentMinSize = NSSize(width: 460, height: 350)
        window.contentView = NSHostingView(rootView: AgreementView(
            url: document.url, agree: agree, cancel: cancel, failed: failed
        ))
        window.delegate = self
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
    @State private var documentTitle: String?
    @State private var submitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(documentTitle ?? "License Agreement")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Read the agreement and choose Agree to continue.")
                    .foregroundStyle(.secondary)
            }
            AgreementPage(url: url, loaded: { documentTitle = $0 }, failed: failed)
                .opacity(documentTitle == nil ? 0 : 1)
                .accessibilityHidden(documentTitle == nil)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(.rect(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(nsColor: .separatorColor))
                        .allowsHitTesting(false)
                }
                .overlay {
                    if documentTitle == nil { ProgressView("Loading agreement…") }
                }
                .task {
                    do {
                        try await Task.sleep(for: .seconds(30))
                        if documentTitle == nil { failed() }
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
                .disabled(documentTitle == nil || submitting)
            }
        }
        .padding(22)
    }
}

private struct AgreementPage: NSViewRepresentable {
    let url: URL
    let loaded: (String) -> Void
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
                """
                (() => {
                    const documentBody = document.querySelector('#eula_content');
                    if (!documentBody?.innerText.trim()) return null;
                    document.body.replaceChildren(documentBody);
                    document.body.removeAttribute('class');
                    document.body.removeAttribute('style');
                    document.head.querySelectorAll('style, link[rel~="stylesheet"]').forEach(el => el.remove());
                    const style = document.createElement('style');
                    style.textContent = `
                        :root { color-scheme: light dark; }
                        body {
                            margin: 0;
                            padding: 16px 20px;
                            background: Canvas;
                            color: CanvasText;
                            font: 14px/1.5 -apple-system, sans-serif;
                            overflow-wrap: anywhere;
                        }
                    `;
                    document.head.append(style);
                    return document.title.trim().slice(0, 160) || 'License Agreement';
                })()
                """,
                in: nil, in: .defaultClient
            ) { [weak self] result in
                guard let self else { return }
                if let title = (try? result.get()) as? String {
                    self.page.loaded(title)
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

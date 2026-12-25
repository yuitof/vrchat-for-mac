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
        window.hideTitleBar()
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
    /// Of the text, once it has loaded.
    @State private var pageHeight: CGFloat = 400

    var body: some View {
        content
            .task {
                do {
                    try await Task.sleep(for: .seconds(30))
                    if documentTitle == nil { failed() }
                } catch { }
            }
    }

    @ViewBuilder
    private var content: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { fullWindow } else { framed }
        #else
        framed
        #endif
    }

    private func page(measured: ((CGFloat) -> Void)? = nil) -> some View {
        AgreementPage(url: url, measured: measured, loaded: { documentTitle = $0 }, failed: failed)
            .opacity(documentTitle == nil ? 0 : 1)
            .accessibilityHidden(documentTitle == nil)
            .background(Color(nsColor: .textBackgroundColor))
    }

    private var framed: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(documentTitle ?? "License Agreement")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Read the agreement and choose Agree to continue.")
                    .foregroundStyle(.secondary)
            }
            page()
                .clipShape(.rect(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(nsColor: .separatorColor))
                        .allowsHitTesting(false)
                }
                .overlay { loading }
            buttons
        }
        .padding(22)
    }

    /// The text fills the window and scrolls under the title and the Liquid Glass buttons, blurred there (ADR-0057).
    /// Only SwiftUI's own scroll views blur under bars, so the web page has its full height and does not scroll.
    @available(macOS 26.0, *)
    private var fullWindow: some View {
        ScrollView {
            page(measured: { pageHeight = $0 }).frame(height: pageHeight)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay { loading }
        .safeAreaBar(edge: .top) {
            VStack(spacing: 2) {
                Text(documentTitle ?? "License Agreement")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text("Read the agreement and choose Agree to continue.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            // Clear of the window's buttons.
            .padding(.horizontal, 92)
            .padding(.top, 18)
            // A line is faint before it reaches the text here.
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity)
        }
        .safeAreaBar(edge: .bottom) {
            buttons.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private var loading: some View {
        if documentTitle == nil { ProgressView("Loading agreement…") }
    }

    private var buttons: some View {
        HStack {
            if submitting { ProgressView("Confirming with Steam…").controlSize(.small) }
            Spacer()
            Button("Disagree", action: cancel)
                .modifier(GlassButton())
                .keyboardShortcut(.cancelAction)
            Button {
                submitting = true
                agree()
            } label: {
                DefaultLabel("Agree")
            }
            .modifier(GlassButton(isDefault: true, fallsBackToProminent: true))
            .disabled(documentTitle == nil || submitting)
        }
    }
}

private struct AgreementPage: NSViewRepresentable {
    let url: URL
    /// Gets the height of the whole text, for a page that is in a scroll view and does not scroll by itself.
    let measured: ((CGFloat) -> Void)?
    let loaded: (String) -> Void
    let failed: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(page: self) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = measured == nil ? WKWebView(frame: .zero, configuration: config)
            : FullHeightWebView(frame: .zero, configuration: config)
        (webView as? FullHeightWebView)?.measured = measured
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
                    if let webView = webView as? FullHeightWebView {
                        webView.isLoaded = true
                        // Page Down and the arrow keys scroll the text at once.
                        webView.window?.makeFirstResponder(webView)
                    }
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

/// A page as high as its text. The scroll view around it scrolls.
private final class FullHeightWebView: WKWebView {
    var measured: ((CGFloat) -> Void)?
    var isLoaded = false { didSet { measure() } }

    override func setFrameSize(_ newSize: NSSize) {
        let changes = newSize.width != frame.width
        super.setFrameSize(newSize)
        if changes { measure() }
    }

    /// The text wraps at the width of the window.
    private func measure() {
        guard isLoaded else { return }
        evaluateJavaScript("document.body.getBoundingClientRect().height", in: nil, in: .defaultClient) { [weak self] result in
            // The page comes from the network. Nothing but a height in reason is used.
            guard let height = (try? result.get()) as? Double, height.isFinite, height > 0 else { return }
            self?.measured?(min(height.rounded(.up), 200_000))
        }
    }

    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }

    /// SwiftUI's scroll view does not answer these keys.
    override func keyDown(with event: NSEvent) {
        guard let scrollView = enclosingScrollView, let key = event.specialKey else { return super.keyDown(with: event) }
        let clip = scrollView.contentView
        let page = clip.bounds.height - clip.contentInsets.top - clip.contentInsets.bottom - 40
        let distance: CGFloat
        switch key {
        case .pageDown: distance = page
        case .pageUp: distance = -page
        case .downArrow: distance = 40
        case .upArrow: distance = -40
        case .end: distance = frame.height
        case .home: distance = -frame.height
        default: return super.keyDown(with: event)
        }
        let target = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: distance)).origin
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            clip.setBoundsOrigin(target)
        } else {
            clip.animator().setBoundsOrigin(target)
        }
        scrollView.reflectScrolledClipView(clip)
    }
}

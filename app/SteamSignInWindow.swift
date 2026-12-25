// SPDX-License-Identifier: MIT
import AppKit
import ImageIO
import SwiftUI

@MainActor
final class SteamSignInWindow: NSWindowController, NSWindowDelegate {
    private let model: SteamSignIn
    private let cancelled: () -> Void
    private var previousPolicy: NSApplication.ActivationPolicy?

    init(makeProcess: @escaping () throws -> Process, cancelled: @escaping () -> Void) {
        self.cancelled = cancelled
        model = SteamSignIn(makeProcess: makeProcess)
        let rect = NSRect(origin: .zero, size: SteamSignInView.contentSize)
        let window = NSWindow(contentRect: rect,
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Steam Sign-In — VRChat"
        window.hideTitleBar()
        window.isReleasedWhenClosed = false
        // Open on the desktop in view instead of switching to another one.
        window.collectionBehavior = .moveToActiveSpace
        window.contentMinSize = rect.size
        window.delegate = self
        let content = NSView(frame: rect)
        let view = NSHostingView(rootView: SteamSignInView(model: model))
        view.frame = content.bounds
        view.autoresizingMask = [.width, .height]
        content.addSubview(view)
        window.contentView = content
        window.setContentSize(rect.size)
        model.retry()
    }

    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        let policy = NSApp.activationPolicy()
        if policy != .regular, NSApp.setActivationPolicy(.regular) { previousPolicy = policy }
        window?.makeKeyAndOrderFront(sender)
        NSApp.activate()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancelled()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        model.disconnect()
        if let previousPolicy {
            NSApp.setActivationPolicy(previousPolicy)
            self.previousPolicy = nil
        }
    }
}

@MainActor
private final class SteamSignIn: ObservableObject {
    enum Stage: String, Decodable {
        case connecting, signIn = "sign-in", code, approve, online, unavailable
    }

    private struct Reply: Decodable {
        let state: Stage
        var qr: String?
        var error: Bool?
        var rememberMe: Bool?
    }

    private struct Request: Encodable {
        enum Action: String, Encodable { case state, credentials, code }
        let action: Action
        var username: String?
        var password: String?
        var code: String?
        var rememberMe: Bool?
    }

    @Published private(set) var stage: Stage = .connecting
    @Published private(set) var qr: NSImage?
    /// The QR modules in white on transparent pixels, for Dark Mode.
    @Published private(set) var qrDark: NSImage?
    @Published private(set) var submitting = false
    @Published private(set) var canRemember = false
    @Published private(set) var signInError = false
    /// Steam accepted an approval or code and is closing its sign-in page.
    @Published private(set) var finishing = false
    @Published var username = ""
    @Published var password = ""
    @Published var code = ""
    @Published var rememberMe = false

    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var pending = false
    private var queuedSubmission: Request?
    private var lastRequest = ContinuousClock.now
    private var poll: Task<Void, Never>?
    private var received = Data()
    private var handoffSince: ContinuousClock.Instant?
    private var codeSubmitted = false
    private let makeProcess: () throws -> Process

    private static let handoffGrace = Duration.seconds(60)

    init(makeProcess: @escaping () throws -> Process) { self.makeProcess = makeProcess }

    func retry() {
        guard process == nil else { return }
        stage = .connecting
        signInError = false
        finishing = false
        handoffSince = nil
        codeSubmitted = false
        do { try connect(makeProcess()) } catch { unavailable() }
    }

    private func connect(_ process: Process) throws {
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        let reader = outputPipe.fileHandleForReading
        reader.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async {
                guard let self, self.output === handle else { return }
                if data.isEmpty { self.unavailable() }
                else { self.receive(data) }
            }
        }
        do { try process.run() }
        catch {
            reader.readabilityHandler = nil
            throw error
        }
        self.process = process
        input = inputPipe.fileHandleForWriting
        _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        output = reader
        poll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.input != nil else { return }
                if self.pending {
                    if ContinuousClock.now - self.lastRequest > .seconds(75) { self.unavailable(); return }
                } else {
                    self.send(Request(action: .state))
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func disconnect() {
        poll?.cancel()
        poll = nil
        output?.readabilityHandler = nil
        output = nil
        try? input?.close()
        input = nil
        pending = false
        if let process, process.isRunning { process.terminate() }
        process = nil
        username = ""
        password = ""
        code = ""
        qr = nil
        qrDark = nil
        queuedSubmission = nil
        received = Data()
    }

    func submitPassword() {
        guard stage == .signIn, !submitting, !username.isEmpty, !password.isEmpty else { return }
        submit(Request(action: .credentials, username: username, password: password,
                       rememberMe: canRemember && rememberMe))
        password = ""
    }

    func submitCode() {
        guard stage == .code, !submitting, !code.isEmpty else { return }
        submit(Request(action: .code, code: code))
        codeSubmitted = true
        code = ""
    }

    private func submit(_ request: Request) {
        submitting = true
        signInError = false
        if pending { queuedSubmission = request }
        else { send(request) }
    }

    private func send(_ request: Request) {
        guard let input else { return }
        do {
            var data = try JSONEncoder().encode(request)
            data.append(10)
            guard data.count <= 8192 else { unavailable(); return }
            try input.write(contentsOf: data)
            pending = true
            lastRequest = .now
        } catch { unavailable() }
    }

    private func receive(_ data: Data) {
        received.append(data)
        guard received.count <= 96 * 1024 else { unavailable(); return }
        guard let newline = received.firstIndex(of: 10) else { return }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: received[..<newline])
        else { unavailable(); return }
        received.removeAll()
        pending = false
        if reply.state == .unavailable || reply.state == .connecting {
            // After an approval or a code, Steam tears down its sign-in page before the
            // connection log reports the session. Keep polling for that result; a page
            // that stays unavailable past the handoff window is a connection failure.
            if stage == .approve || (stage == .code && codeSubmitted) {
                let start = handoffSince ?? .now
                handoffSince = start
                finishing = true
                if ContinuousClock.now - start < Self.handoffGrace {
                    resumeAfterReply()
                    return
                }
            }
            if reply.state == .unavailable { unavailable(); return }
        } else {
            handoffSince = nil
            finishing = false
            // A rejected code, or Steam asking again, needs another entry before a handoff.
            if reply.state != .code || reply.error == true { codeSubmitted = false }
        }
        if reply.state != .connecting || stage == .connecting { stage = reply.state }
        if stage == .online {
            disconnect()
            return
        }
        if reply.state == .signIn {
            if !canRemember || reply.rememberMe == nil { rememberMe = reply.rememberMe ?? false }
            canRemember = reply.rememberMe != nil
        }
        if let uri = reply.qr, uri.count <= 60_000 {
            let prefixes = ["data:image/gif;base64,", "data:image/png;base64,"]
            if let prefix = prefixes.first(where: { uri.hasPrefix($0) }),
               let bytes = Data(base64Encoded: String(uri.dropFirst(prefix.count))),
               let source = CGImageSourceCreateWithData(bytes as CFData, nil),
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int, (21...256).contains(width),
               properties[kCGImagePropertyPixelHeight] as? Int == width,
               let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                qr = NSImage(cgImage: image, size: Self.qrSize)
                qrDark = Self.whiteModules(image).map { NSImage(cgImage: $0, size: Self.qrSize) }
            } else if reply.state != .signIn {
                qr = nil
                qrDark = nil
            }
        }
        if reply.error == true { signInError = true }
        resumeAfterReply()
    }

    private static let qrSize = NSSize(width: 160, height: 160)

    /// Redraws a QR code at its own pixel size with dark modules in opaque white and everything
    /// else transparent. Each pixel is either on or off, so nearest-neighbour scaling stays sharp.
    private static func whiteModules(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        // Transparent source pixels count as the white quiet zone.
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rect)
        context.interpolationQuality = .none
        context.draw(image, in: rect)
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for offset in stride(from: 0, to: width * height * 4, by: 4) {
            let luma = 2126 * Int(pixels[offset]) + 7152 * Int(pixels[offset + 1])
                + 722 * Int(pixels[offset + 2])
            let value: UInt8 = luma < 128 * 10_000 ? 255 : 0
            for channel in 0..<4 { pixels[offset + channel] = value }
        }
        return context.makeImage()
    }

    private func resumeAfterReply() {
        if let request = queuedSubmission {
            queuedSubmission = nil
            if !finishing && ((request.action == .credentials && stage == .signIn) ||
                              (request.action == .code && stage == .code)) {
                send(request)
                return
            }
        }
        submitting = false
    }

    private func unavailable() {
        stage = .unavailable
        finishing = false
        handoffSince = nil
        submitting = false
        disconnect()
    }
}

private struct SteamSignInView: View {
    private static let logo = Bundle.main.url(forResource: "SteamLogo", withExtension: "svg")
        .flatMap { NSImage(contentsOf: $0) }
    private static let logoHeight: CGFloat = 50
    private static let formHeight: CGFloat = logo == nil ? 208 : 144
    private static let qrHeight: CGFloat = 208
    private static let dividerHeight: CGFloat = 16
    private static let sectionSpacing: CGFloat = 12
    private static let headerSpacing: CGFloat = 20
    private static let verticalInset: CGFloat = logo == nil ? 28 : 20

    /// Without the logo, a title takes the place of the title bar's (ADR-0057).
    private static let titleHeight: CGFloat = {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), logo == nil { return 24 }
        #endif
        return 0
    }()

    static var contentSize: NSSize {
        let options = formHeight + dividerHeight + qrHeight + 2 * sectionSpacing
        let attributionHeight: CGFloat = 40 // Three lines at the window's fixed width.
        let branding = logo == nil ? 0 : logoHeight + attributionHeight + 2 * headerSpacing
        return NSSize(width: 410, height: options + branding + titleHeight + 2 * verticalInset)
    }

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: SteamSignIn

    var body: some View {
        VStack(spacing: Self.headerSpacing) {
            if let logo = Self.logo {
                Image(nsImage: logo)
                    .renderingMode(colorScheme == .dark ? .template : .original)
                    .resizable()
                    .scaledToFit()
                    .frame(height: Self.logoHeight)
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
            }
            signInContent.frame(maxHeight: .infinity)
            if Self.logo != nil {
                Text("©2026 Valve Corporation. Steam and the Steam logo are trademarks and/or registered trademarks of Valve Corporation in the U.S. and/or other countries.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, Self.verticalInset)
        .padding(.top, Self.titleHeight)
        .frame(width: Self.contentSize.width, height: Self.contentSize.height)
        .overlay(alignment: .top) {
            if Self.titleHeight > 0 {
                Text("Steam Sign-In").font(.headline).padding(.top, 18).accessibilityAddTraits(.isHeader)
            }
        }
        // Beside the window's buttons. Before macOS 26, a title bar is above the content.
        .ignoresSafeArea(.container, edges: .top)
    }

    private var signInContent: some View {
        Group {
            switch model.finishing ? .online : model.stage {
            case .connecting:
                ProgressView("Opening Steam sign-in…")
            case .online:
                ProgressView(model.stage == .online ? "Signed in. Starting Steam…" : "Finishing sign-in…")
            case .unavailable:
                VStack(spacing: 12) {
                    Text("Couldn’t connect to Steam sign-in.")
                    Button(action: model.retry) { DefaultLabel("Try Again") }.modifier(GlassButton(isDefault: true))
                }
            case .approve:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Approve the sign-in in the Steam Mobile app.")
                }
            case .code:
                VStack(spacing: 12) {
                    Text("Enter the Steam Guard code Steam requested.")
                    SecureField("Steam Guard code", text: $model.code)
                        .onSubmit(model.submitCode)
                    Button(action: model.submitCode) { DefaultLabel("Verify") }
                        .modifier(GlassButton(isDefault: true))
                        .disabled(model.code.isEmpty || model.submitting)
                    if model.signInError { signInError("Steam couldn’t verify that code. Try again.") }
                }
            case .signIn:
                signInOptions
            }
        }
    }

    private var signInOptions: some View {
        VStack(spacing: Self.sectionSpacing) {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Steam account name", text: $model.username)
                SecureField("Password", text: $model.password)
                    .onSubmit(model.submitPassword)
                HStack {
                    Toggle("Remember me", isOn: $model.rememberMe)
                        .toggleStyle(.checkbox)
                        .disabled(!model.canRemember || model.submitting)
                    Spacer()
                    Button(action: model.submitPassword) { DefaultLabel("Sign In") }
                        .modifier(GlassButton(isDefault: true, fallsBackToProminent: true))
                        .disabled(model.username.isEmpty || model.password.isEmpty || model.submitting)
                }
                .padding(.top, 12)
                if model.signInError { signInError("Steam couldn’t sign you in. Try again.") }
            }
            .padding(.horizontal, 20)
            .frame(height: Self.formHeight)

            HStack(spacing: 10) {
                Rectangle().fill(.separator).frame(height: 1).accessibilityHidden(true)
                Text("or").font(.caption).foregroundStyle(.secondary)
                Rectangle().fill(.separator).frame(height: 1).accessibilityHidden(true)
            }
            .frame(height: Self.dividerHeight)

            VStack(spacing: 8) {
                Group {
                    if let qr = model.qr {
                        signInQRCode(qr)
                            .accessibilityElement(children: .ignore)
                            .accessibilityAddTraits(.isImage)
                            .accessibilityLabel("Steam sign-in QR code")
                    } else {
                        ProgressView("Waiting for Steam’s QR code…")
                    }
                }
                .frame(width: 184, height: 184)
                Text("Scan with Steam Mobile and approve the sign-in.")
                    .foregroundStyle(.secondary)
            }
            .frame(height: Self.qrHeight)
        }
    }

    @ViewBuilder
    private func signInQRCode(_ qr: NSImage) -> some View {
        if colorScheme == .dark, let white = model.qrDark {
            // Already white on transparent. SwiftUI filters here would resample the small
            // source image smoothly and blur the modules.
            pixelImage(white).padding(8)
        } else {
            pixelImage(qr).padding(8).background(.white, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func pixelImage(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .interpolation(.none)
            .resizable()
            .scaledToFit()
    }

    private func signInError(_ message: String) -> some View {
        Text(message)
            .font(.callout)
            .foregroundStyle(.red)
            .accessibilityAddTraits(.updatesFrequently)
    }
}

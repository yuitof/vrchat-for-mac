// SPDX-License-Identifier: MIT
import AppKit
import ImageIO
import SwiftUI

@MainActor
final class SteamSignInWindow: NSWindowController, NSWindowDelegate {
    private let model: SteamSignIn
    private let cancelled: () -> Void
    private var previousPolicy: NSApplication.ActivationPolicy?

    init(process: Process, cancelled: @escaping () -> Void, failed: @escaping () -> Void,
         openDesktop: @escaping () -> Void) throws {
        self.cancelled = cancelled
        model = SteamSignIn(failed: failed)
        let rect = NSRect(x: 0, y: 0, width: 410, height: 430)
        let window = NSWindow(contentRect: rect,
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Steam Sign-In"
        window.isReleasedWhenClosed = false
        window.contentMinSize = rect.size
        window.delegate = self
        let content = NSView(frame: rect)
        let view = NSHostingView(rootView: SteamSignInView(model: model, openDesktop: openDesktop))
        view.frame = content.bounds
        view.autoresizingMask = [.width, .height]
        content.addSubview(view)
        window.contentView = content
        window.setContentSize(rect.size)
        window.center()
        try model.connect(process)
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
    }

    @Published private(set) var stage: Stage = .connecting
    @Published private(set) var qr: NSImage?
    @Published private(set) var submitting = false
    @Published var username = ""
    @Published var password = ""
    @Published var code = ""

    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var pending = false
    private var queuedSubmission: [String: String]?
    private var lastRequest = ContinuousClock.now
    private var poll: Task<Void, Never>?
    private var received = Data()
    private let failed: () -> Void

    init(failed: @escaping () -> Void) { self.failed = failed }

    func connect(_ process: Process) throws {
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
                    self.send(["action": "state"])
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
        if let process, process.isRunning { process.terminate() }
        process = nil
        username = ""
        password = ""
        code = ""
        qr = nil
        queuedSubmission = nil
        received = Data()
    }

    func submitPassword() {
        guard stage == .signIn, !submitting, !username.isEmpty, !password.isEmpty else { return }
        submit(["action": "credentials", "username": username, "password": password])
        password = ""
    }

    func submitCode() {
        guard stage == .code, !submitting, !code.isEmpty else { return }
        submit(["action": "code", "code": code])
        code = ""
    }

    private func submit(_ request: [String: String]) {
        submitting = true
        if pending { queuedSubmission = request }
        else { send(request) }
    }

    private func send(_ request: [String: String]) {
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
        if reply.state == .unavailable { unavailable(); return }
        if reply.state != .connecting || stage == .connecting { stage = reply.state }
        if stage == .online {
            disconnect()
            return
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
                qr = NSImage(cgImage: image, size: NSSize(width: 160, height: 160))
            } else if reply.state != .signIn {
                qr = nil
            }
        }
        if reply.error == true {
            unavailable()
            return
        }
        if let request = queuedSubmission {
            queuedSubmission = nil
            if (request["action"] == "credentials" && stage == .signIn) ||
               (request["action"] == "code" && stage == .code) {
                send(request)
                return
            }
        }
        submitting = false
    }

    private func unavailable() {
        stage = .unavailable
        submitting = false
        disconnect()
        failed()
    }
}

private struct SteamSignInView: View {
    private enum Method: String, CaseIterable, Identifiable {
        case qr = "QR Code"
        case password = "Password"
        var id: String { rawValue }
    }

    @ObservedObject var model: SteamSignIn
    let openDesktop: () -> Void
    @State private var method = Method.qr

    var body: some View {
        VStack(spacing: 18) {
            Group {
                switch model.stage {
                case .connecting:
                    ProgressView("Opening Steam sign-in…")
                case .online:
                    ProgressView("Signed in. Starting Steam…")
                case .unavailable:
                    Text("Steam sign-in failed.")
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
                        Button("Verify", action: model.submitCode)
                            .disabled(model.code.isEmpty || model.submitting)
                    }
                case .signIn:
                    VStack(spacing: 16) {
                        Picker("Sign-in method", selection: $method) {
                            ForEach(Method.allCases) { choice in Text(choice.rawValue).tag(choice) }
                        }
                        .pickerStyle(.segmented)
                        if method == .qr {
                            if let qr = model.qr {
                                Image(nsImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 196, height: 196)
                                    .padding(8)
                                    .background(.white, in: RoundedRectangle(cornerRadius: 6))
                                    .accessibilityLabel("Steam sign-in QR code")
                                Text("Scan with Steam Mobile and approve the sign-in.")
                                    .foregroundStyle(.secondary)
                            } else {
                                ProgressView("Waiting for Steam’s QR code…")
                            }
                        } else {
                            TextField("Steam account name", text: $model.username)
                            SecureField("Password", text: $model.password)
                                .onSubmit(model.submitPassword)
                            Button("Sign In", action: model.submitPassword)
                                .disabled(model.username.isEmpty || model.password.isEmpty || model.submitting)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Button("Open Steam Desktop", action: openDesktop)
        }
        .padding(28)
        .frame(width: 410, height: 430)
    }
}

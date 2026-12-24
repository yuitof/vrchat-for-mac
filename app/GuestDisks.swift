// SPDX-License-Identifier: MIT
//
// Adds guest disks from Settings (ADR-0049). The app's installer creates the disk while VRChat
// keeps running: it downloads the Linux system of this app's release or copies a disk image.

import AppKit
import SwiftUI

@MainActor
final class GuestDisks: ObservableObject {
    enum System {
        /// The Linux system of this app's release in REPOSITORY.
        case release(repository: String)
        /// A copy of a system.img.
        case image(URL)
    }

    /// Nil also after a cancelled addition, and once the new disk is chosen.
    @Published private(set) var addition: SettingsSnapshot.DiskAddition?
    var isAdding: Bool { addition?.isRunning == true }

    let log: URL
    private var installer: Process?
    private var cancelled = false

    init(log: URL) { self.log = log }

    /// The installer writes to the log itself, so it finishes the disk even if the launcher quits.
    func add(_ name: String, system: System) {
        guard !isAdding else { return }
        cancelled = false
        let process = switch system {
        case .release(let repository):
            Installer.process(["--disk-only"], instance: name, repository: repository)
        case .image(let image):
            Installer.process(["--disk-only", "--system-image", image.path], instance: name, repository: nil)
        }
        do {
            try Installer.createLog(log)
            let reader = try FileHandle(forReadingFrom: log)
            let writer = try FileHandle(forWritingTo: log)
            process.standardOutput = writer
            process.standardError = writer
            try process.run()
            try? writer.close()
            installer = process
            addition = .init(name: name, state: .running(step: "Preparing"))
            Task { await follow(process, reader, adding: name) }
        } catch {
            addition = .init(name: name, state: .failed(
                reason: "The installer did not start. \(error.localizedDescription)"))
        }
    }

    func cancel() {
        guard let installer, installer.isRunning else { return }
        cancelled = true
        installer.terminate()
    }

    /// The settings with the disk NAME are saved, so there is nothing more to say about adding it.
    func chose(_ name: String) {
        if addition == .init(name: name, state: .added) { addition = nil }
    }

    private func follow(_ process: Process, _ reader: FileHandle, adding name: String) async {
        let output = InstallerOutput()
        while process.isRunning {
            if let step = output.append((try? reader.readToEnd()) ?? Data()) {
                addition = .init(name: name, state: .running(step: step))
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        _ = output.append((try? reader.readToEnd()) ?? Data())
        try? reader.close()
        let reason = output.finish()
        if process.terminationReason == .exit, process.terminationStatus == 0 {
            addition = .init(name: name, state: .added)
        } else if cancelled {
            addition = nil
        } else {
            addition = .init(name: name, state: .failed(reason: reason.isEmpty ? "The installer stopped." : reason))
        }
        installer = nil
    }
}

/// Asks for a new disk: in a sheet of the Settings window, or in a window over the game, whose own
/// Settings panel is in another process.
@MainActor
final class AddGuestDiskDialog: NSObject, NSWindowDelegate {
    typealias Disk = (name: String, system: GuestDisks.System)

    private static let title = "Add Guest Disk"
    private var window: NSWindow?
    private var continuation: CheckedContinuation<Disk?, Never>?

    var isOpen: Bool { window != nil }

    /// Returns nil if the user cancels, or at once if the dialog is already open, which then comes forward.
    func run(over parent: NSWindow?, existing: [String]) async -> Disk? {
        if let window {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return nil
        }
        // A sheet has no title bar.
        let form = AddGuestDiskForm(existing: existing, title: parent == nil ? nil : Self.title,
                                    chooseImage: { [weak self] in await self?.chooseImage() },
                                    finish: { [weak self] in self?.finish($0) })
        let content = NSHostingController(rootView: form)
        let window = NSWindow(contentViewController: content)
        window.title = Self.title
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        // AppKit ignores Quit while a sheet is open. The launcher must still quit when the game closes.
        window.preventsApplicationTerminationWhenModal = false
        self.window = window
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            if let parent {
                parent.beginSheet(window)
            } else {
                // Also over the game in its fullscreen space, on the display with the pointer.
                window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
                let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
                window.setContentSize(content.view.fittingSize)
                if let visible = screen?.visibleFrame {
                    window.setFrameOrigin(CGPoint(x: visible.midX - window.frame.width / 2,
                                                  y: visible.midY - window.frame.height / 2))
                }
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func finish(_ disk: Disk?) {
        guard let window, let continuation else { return }
        self.window = nil
        self.continuation = nil
        window.delegate = nil
        if let parent = window.sheetParent { parent.endSheet(window) }
        window.close()
        continuation.resume(returning: disk)
    }

    func windowWillClose(_ notification: Notification) { finish(nil) }

    private func chooseImage() async -> URL? {
        guard let window else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.message = "Choose a system.img. The original stays unchanged."
        panel.preventsApplicationTerminationWhenModal = false
        return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
    }
}

/// A new disk's name and the Linux system it starts with.
private struct AddGuestDiskForm: View {
    let existing: [String]
    let title: String?
    let chooseImage: () async -> URL?
    let finish: (AddGuestDiskDialog.Disk?) -> Void

    @State private var name = ""
    @State private var usesImage = ReleaseCheck.repository == nil
    @State private var image: URL?

    private var nameError: String? {
        if name.isEmpty { return nil }
        if !Runtime.validInstanceName(name) { return "Use lowercase letters, digits and hyphens." }
        if existing.contains(name) { return "A guest disk named “\(name)” already exists." }
        return nil
    }

    private var system: GuestDisks.System? {
        if usesImage { return image.map { .image($0) } }
        return ReleaseCheck.repository.map { .release(repository: $0) }
    }

    private var explanation: String {
        if !usesImage {
            return "The disk starts empty, with its own Steam sign-in and VRChat installation. It uses space only as data is written."
        }
        let copy = "The disk starts as a copy of the image, with any Steam sign-in and VRChat installation on it."
        return ReleaseCheck.repository != nil ? copy
            : copy + " This app was built from source, so make an image for it with scripts/build-rootfs.sh --image."
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("second-account"))
                    if ReleaseCheck.repository != nil {
                        Picker("Linux system", selection: $usesImage) {
                            Text("Download (about 260 MB)").tag(false)
                            Text("Copy a disk image").tag(true)
                        }
                    }
                    if usesImage {
                        LabeledContent("Disk image") {
                            HStack {
                                if let image {
                                    Text((image.path as NSString).abbreviatingWithTildeInPath)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(image.path)
                                }
                                Button("Choose…") { Task { if let chosen = await chooseImage() { image = chosen } } }
                            }
                        }
                    }
                } header: {
                    if let title { Text(title) }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let nameError { Text(nameError).foregroundStyle(.red) }
                        Text(explanation).foregroundStyle(.secondary)
                    }
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Add Disk") {
                    if let system { finish((name, system)) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || nameError != nil || system == nil)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 440)
    }
}

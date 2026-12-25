// SPDX-License-Identifier: MIT
//
// Creates guest disks from Settings (ADR-0049). The app's installer downloads the Linux system for
// the disk while VRChat keeps running.

import AppKit
import SwiftUI

@MainActor
final class GuestDisks: ObservableObject {
    /// Nil also after a cancelled addition, and once the new disk is chosen.
    @Published private(set) var addition: SettingsSnapshot.DiskAddition?
    var isAdding: Bool { addition?.isRunning == true }

    let log: URL
    private var installer: Process?
    private var cancelled = false

    init(log: URL) { self.log = log }

    /// The installer writes to the log itself, so it finishes the disk even if the launcher quits.
    func add(_ name: String) {
        guard !isAdding else { return }
        cancelled = false
        let process = Installer.process(["--disk-only"], instance: name, repository: ReleaseCheck.repository)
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

/// Asks for a new disk's name: in a sheet of the Settings window, or in a window over the game, whose own
/// Settings panel is in another process.
@MainActor
final class AddGuestDiskDialog: NSObject, NSWindowDelegate {
    private static let title = "New Guest Disk"
    private var window: NSWindow?
    private var continuation: CheckedContinuation<String?, Never>?

    var isOpen: Bool { window != nil }

    /// Returns nil if the user cancels, or at once if the dialog is already open, which then comes forward.
    func run(over parent: NSWindow?, existing: [String]) async -> String? {
        if let window {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return nil
        }
        // A sheet has no title bar.
        let form = AddGuestDiskForm(existing: existing, title: parent == nil ? nil : Self.title) { [weak self] in
            self?.finish($0)
        }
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

    private func finish(_ name: String?) {
        guard let window, let continuation else { return }
        self.window = nil
        self.continuation = nil
        window.delegate = nil
        if let parent = window.sheetParent { parent.endSheet(window) }
        window.close()
        continuation.resume(returning: name)
    }

    func windowWillClose(_ notification: Notification) { finish(nil) }
}

private struct AddGuestDiskForm: View {
    let existing: [String]
    let title: String?
    /// Gets nil if the user cancels.
    let finish: (String?) -> Void

    @State private var name = ""

    private var nameError: String? {
        if name.isEmpty { return nil }
        if !Runtime.validInstanceName(name) { return "Use lowercase letters, digits and hyphens." }
        if existing.contains(name) { return "A guest disk named “\(name)” already exists." }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("second-account"))
                } header: {
                    if let title { Text(title) }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let nameError { Text(nameError).foregroundStyle(.red) }
                        Text("The disk starts empty, with its own Steam sign-in and VRChat installation. The Linux system for it is downloaded now, about 260 MB. The disk uses space only as data is written.")
                            .foregroundStyle(.secondary)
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
                Button("Create Disk") { finish(name) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty || nameError != nil)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 440)
    }
}

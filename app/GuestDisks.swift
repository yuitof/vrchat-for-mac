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

    /// The disk being added, and the installer's current step.
    @Published private(set) var adding: String?
    @Published private(set) var step = ""
    /// How the last addition ended. A cancelled one leaves both empty.
    @Published private(set) var added: String?
    @Published private(set) var failure: String?

    let log: URL
    private var installer: Process?
    private var cancelled = false

    init(log: URL) { self.log = log }

    /// The installer writes to the log itself, so it finishes the disk even if the launcher quits.
    func add(_ name: String, system: System) {
        guard adding == nil else { return }
        added = nil
        failure = nil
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
            adding = name
            step = "Preparing"
            Task { await follow(process, reader) }
        } catch {
            failure = "Could not start the installer. \(error.localizedDescription)"
        }
    }

    func cancel() {
        guard let installer, installer.isRunning else { return }
        cancelled = true
        installer.terminate()
    }

    private func follow(_ process: Process, _ reader: FileHandle) async {
        let output = InstallerOutput()
        while process.isRunning {
            if let next = output.append((try? reader.readToEnd()) ?? Data()) { step = next }
            try? await Task.sleep(for: .milliseconds(300))
        }
        _ = output.append((try? reader.readToEnd()) ?? Data())
        try? reader.close()
        let reason = output.finish()
        if process.terminationReason == .exit, process.terminationStatus == 0 {
            added = adding
        } else if !cancelled {
            failure = reason.isEmpty ? "The installer stopped." : reason
        }
        installer = nil
        adding = nil
    }
}

/// Asks for a new disk's name and the Linux system it starts with.
struct AddGuestDiskSheet: View {
    let existing: [String]
    let add: (String, GuestDisks.System) -> Void

    @Environment(\.dismiss) private var dismiss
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
                                Button("Choose…", action: chooseImage)
                            }
                        }
                    }
                } header: {
                    Text("Add guest disk")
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
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Disk") {
                    guard let system else { return }
                    add(name, system)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || nameError != nil || system == nil)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 440)
        .background(QuittableSheet())
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.message = "Choose a system.img. The original stays unchanged."
        if panel.runModal() == .OK { image = panel.url }
    }
}

/// AppKit ignores Quit while a sheet is open. The launcher must still quit when the game closes.
private struct QuittableSheet: NSViewRepresentable {
    final class SheetView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.preventsApplicationTerminationWhenModal = false
        }
    }

    func makeNSView(context: Context) -> SheetView { SheetView() }
    func updateNSView(_ view: SheetView, context: Context) {}
}

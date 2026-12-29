// SPDX-License-Identifier: MIT
//
// Creates guest disks from Settings (ADR-0049). The app's installer downloads the Linux system for
// the disk while VRChat keeps running.

import Foundation

@MainActor
final class GuestDisks: ObservableObject {
    /// Nil also after a cancelled addition, and once the new disk is ready.
    @Published private(set) var addition: SettingsSnapshot.DiskAddition?
    var isAdding: Bool { addition?.isRunning == true }

    let log: URL
    /// A new disk that is to be used is ready.
    var useDisk: (String) -> Void = { _ in }
    private static let firstStep = "Preparing"
    private var installer: Process?
    private var cancelled = false

    init(log: URL) { self.log = log }

    /// The installer writes to the log itself, so it finishes the disk even if the launcher quits.
    func add(_ disk: NewGuestDisk) {
        guard !isAdding else { return }
        cancelled = false
        let name = disk.name
        let process = Installer.process(["--disk-only", "--capacity", String(disk.capacityGiB)], instance: name,
                                        repository: ReleaseCheck.repository)
        do {
            try Installer.createLog(log)
            let reader = try FileHandle(forReadingFrom: log)
            let writer = try FileHandle(forWritingTo: log)
            process.standardOutput = writer
            process.standardError = writer
            try process.run()
            try? writer.close()
            installer = process
            addition = .init(name: name, capacityGiB: disk.capacityGiB, state: .running(step: Self.firstStep))
            Task { await follow(process, reader, adding: name) }
        } catch {
            addition = .init(name: name, capacityGiB: disk.capacityGiB, state: .failed(
                reason: "The installer did not start. \(error.localizedDescription)"))
        }
    }

    func cancel() {
        guard let installer, installer.isRunning else { return }
        cancelled = true
        installer.terminate()
    }

    func dismissFailure() {
        if !isAdding { addition = nil }
    }

    func choose(_ isChosen: Bool) {
        if isAdding { addition?.isChosen = isChosen }
    }

    private func follow(_ process: Process, _ reader: FileHandle, adding name: String) async {
        let output = InstallerOutput()
        var step = Self.firstStep
        while process.isRunning {
            if let new = output.append((try? reader.readToEnd()) ?? Data()) { step = new }
            let state = SettingsSnapshot.DiskAddition.State.running(step: step, fraction: output.fraction)
            if addition?.state != state { addition?.state = state }
            try? await Task.sleep(for: .milliseconds(300))
        }
        _ = output.append((try? reader.readToEnd()) ?? Data())
        try? reader.close()
        let reason = output.finish()
        if process.terminationReason == .exit, process.terminationStatus == 0 {
            let isChosen = addition?.isChosen == true
            addition = nil
            if isChosen { useDisk(name) }
        } else if cancelled {
            addition = nil
        } else {
            addition?.state = .failed(reason: reason.isEmpty ? "The installer stopped." : reason)
        }
        installer = nil
    }
}

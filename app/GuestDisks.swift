// SPDX-License-Identifier: MIT
//
// Adds guest disks from Settings (ADR-0049). The app's installer downloads the Linux system for
// the disk while VRChat keeps running.

import Foundation

@MainActor
final class GuestDisks: ObservableObject {
    enum End {
        case ready, stopped
        case failed(reason: String)
    }

    /// Nil also once the new disk is ready.
    @Published private(set) var download: SettingsSnapshot.Download?

    let log: URL
    var ended: (_ name: String, End) -> Void = { _, _ in }
    private var installer: Process?
    private var stopped = false

    init(log: URL) { self.log = log }

    /// The installer writes to the log itself, so it finishes the disk even if the launcher quits.
    func add(_ disk: NewGuestDisk) throws {
        let process = Installer.process(["--disk-only", "--capacity", String(disk.capacityGiB)], instance: disk.name,
                                        repository: ReleaseCheck.repository)
        try Installer.createLog(log)
        let reader = try FileHandle(forReadingFrom: log)
        let writer = try FileHandle(forWritingTo: log)
        process.standardOutput = writer
        process.standardError = writer
        try process.run()
        try? writer.close()
        stopped = false
        installer = process
        download = .init(name: disk.name, capacityGiB: disk.capacityGiB)
        Task { await follow(process, reader, adding: disk.name) }
    }

    func stop() {
        guard let installer, installer.isRunning else { return }
        stopped = true
        installer.terminate()
    }

    private func follow(_ process: Process, _ reader: FileHandle, adding name: String) async {
        let output = InstallerOutput()
        while process.isRunning {
            var now = download
            // The first and the last step have no task of their own, and take a moment.
            if let step = output.append((try? reader.readToEnd()) ?? Data()), let word = step.split(separator: " ").first,
               let task = SettingsSnapshot.Download.CurrentTask(rawValue: String(word)) { now?.task = task }
            now?.fraction = output.fraction
            if download != now { download = now }
            try? await Task.sleep(for: .milliseconds(300))
        }
        _ = output.append((try? reader.readToEnd()) ?? Data())
        try? reader.close()
        let reason = output.finish()
        installer = nil
        download = nil
        if process.terminationReason == .exit, process.terminationStatus == 0 {
            ended(name, .ready)
        } else if stopped {
            ended(name, .stopped)
        } else {
            ended(name, .failed(reason: reason.isEmpty ? "The installer stopped." : reason))
        }
    }
}

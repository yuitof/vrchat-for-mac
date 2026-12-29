// SPDX-License-Identifier: MIT
//
// Runs the installer that the app carries (install.sh): to update the app and its guest disk
// (ADR-0033) and to add guest disks from Settings (ADR-0049).

import Foundation

enum Installer {
    /// The guest kernel and helper scripts that build-app.sh copies into the bundle.
    static let workspace = Bundle.main.bundleURL
        .appending(path: "Contents/Resources/Runtime", directoryHint: .isDirectory)

    /// The installer for this app bundle and the guest disk INSTANCE. Foundation makes the child
    /// lead its own process group, so terminate() also stops the downloads it runs.
    static func process(_ arguments: [String], instance: String, repository: String?) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [workspace.appending(path: "install.sh").path, "--app", Bundle.main.bundleURL.path]
            + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["VFM_INSTANCE"] = instance
        if let repository { environment["VFM_REPO"] = repository }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        return process
    }

    /// Creates or empties a log that only the user can read.
    static func createLog(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else { throw POSIXError(.EACCES) }
    }
}

/// Reads what the installer prints: its steps for the status text and its errors for an alert.
/// A pipe's handler and the termination handler call it from different threads.
final class InstallerOutput: @unchecked Sendable {
    private let lock = NSLock()
    private let log: FileHandle?
    private var partial = Data()
    private var errors: [String] = []

    /// LOG receives a copy of the output, unless the installer writes its log itself.
    init(log: FileHandle? = nil) { self.log = log }

    /// Returns the latest "==> " step among the complete lines in DATA.
    func append(_ data: Data) -> String? {
        lock.withLock {
            guard !data.isEmpty else { return nil }
            try? log?.write(contentsOf: data)
            partial.append(data)
            guard let end = partial.lastIndex(of: UInt8(ascii: "\n")) else { return nil }
            let lines = String(decoding: partial[..<end], as: UTF8.self).split(separator: "\n").map(String.init)
            partial.removeSubrange(...end)
            note(lines)
            return lines.last(where: { $0.hasPrefix("==> ") }).map { String($0.dropFirst(4)) }
        }
    }

    /// How much of the current download is done. curl writes its progress bar again and again after a carriage return, and
    /// ends the line when it has the file.
    var fraction: Double? {
        lock.withLock {
            guard let bar = String(decoding: partial, as: UTF8.self).split(separator: "\r").last(where: { $0.hasSuffix("%") }),
                  let percent = bar.dropLast().split(separator: " ").last.flatMap({ Double($0) }) else { return nil }
            return min(max(percent / 100, 0), 1)
        }
    }

    /// Closes the log and returns the installer's last error lines.
    func finish() -> String {
        lock.withLock {
            note([String(decoding: partial, as: UTF8.self)])
            partial.removeAll()
            try? log?.close()
            return errors.joined(separator: "\n")
        }
    }

    private func note(_ lines: [String]) {
        let found = lines.compactMap { line in
            line.hasPrefix("Error: ") ? String(line.dropFirst(7)) : line.hasPrefix("  - ") ? line : nil
        }
        if !found.isEmpty { errors = Array((errors + found).suffix(4)) }
    }
}

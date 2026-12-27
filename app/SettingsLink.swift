// SPDX-License-Identifier: MIT
//
// Requests from the game window's sidebar to the launcher (ADR-0048). The sidebar runs in the
// executor, which handles guest data in a sandbox, so the launcher owns the settings and checks
// every request. Each connection carries one JSON request, ended by a newline, and one JSON reply.

import Darwin
import Foundation

struct SettingsRequest: Codable {
    enum Action: String, Codable {
        case load, check, apply, chooseScreenshotsFolder, openPictures, openWebsite
        case addGuestDisk, cancelGuestDisk, chooseComingDisk, showGuestDiskLog, deleteGuestDisk

        /// The user can take any time in the launcher's dialog. The launcher answers the rest at once.
        var opensDialog: Bool { self == .chooseScreenshotsFolder || self == .deleteGuestDisk }
    }

    static let maximumBytes = 8192

    var action: Action
    var configuration: VMConfiguration?
    var cameraQuality: String?
    var audio: AudioSettings?
    /// The disk to create.
    var newDisk: NewGuestDisk?
    /// The name of the disk to delete.
    var disk: String?
    /// Whether the disk that is being created becomes the disk to use.
    var isChosen: Bool?
}

struct SettingsReply: Codable {
    var snapshot: SettingsSnapshot
    /// Why the settings cannot be saved, or nil.
    var error: String?
    /// The folder the user chose in the launcher's panel.
    var screenshotsFolder: String?
}

enum SettingsClient {
    private static let maximumReplyBytes = 1 << 18

    static func send(_ request: SettingsRequest, to socketPath: String) async throws -> SettingsReply {
        let body = try JSONEncoder().encode(request) + [UInt8(ascii: "\n")]
        let timeout = request.action.opensDialog ? 0 : 10
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try JSONDecoder().decode(SettingsReply.self,
                                             from: exchange(body, with: socketPath, timeout: timeout))
                })
            }
        }
    }

    /// Blocks until the launcher closes the connection.
    private static func exchange(_ body: Data, with path: String, timeout: Int) throws -> Data {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw lastError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw lastError() }

        try handle.write(contentsOf: body)
        var reply = Data()
        while let part = try handle.read(upToCount: 1 << 16), !part.isEmpty {
            reply.append(part)
            guard reply.count <= maximumReplyBytes else { throw POSIXError(.EMSGSIZE) }
        }
        return reply
    }

    private static func lastError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

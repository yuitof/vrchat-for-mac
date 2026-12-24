// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import Network

/// Answers the game window's sidebar on a private host socket (SettingsLink.swift).
@MainActor
final class SettingsServer {
    let socketPath: String
    private let directory: String
    private let listener: NWListener

    init(answer: @escaping @MainActor (SettingsRequest) async throws -> SettingsReply) throws {
        // mkdtemp creates a folder that only this user can open.
        var template = Array("/tmp/vfm-settings.XXXXXX".utf8CString)
        guard let directory = template.withUnsafeMutableBufferPointer({ buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.directory = directory
        socketPath = directory + "/settings"
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: socketPath)
        do {
            listener = try NWListener(using: parameters)
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw error
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            Self.receive(on: connection, after: Data()) { request in
                Task { @MainActor in
                    let reply = try? await JSONEncoder().encode(answer(request))
                    connection.send(content: reply, contentContext: .finalMessage,
                                    completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        listener.start(queue: .main)
    }

    deinit {
        listener.cancel()
        try? FileManager.default.removeItem(atPath: directory)
    }

    /// Reads one request. Anything longer, incomplete or malformed closes the connection.
    private nonisolated static func receive(on connection: NWConnection, after received: Data,
                                            then complete: @escaping (SettingsRequest) -> Void) {
        connection.receive(minimumIncompleteLength: 1,
                           maximumLength: SettingsRequest.maximumBytes) { data, _, isComplete, error in
            let received = received + (data ?? Data())
            if let end = received.firstIndex(of: UInt8(ascii: "\n")), end < SettingsRequest.maximumBytes,
               let request = try? JSONDecoder().decode(SettingsRequest.self, from: received[..<end]) {
                complete(request)
            } else if isComplete || error != nil || received.count >= SettingsRequest.maximumBytes
                || received.contains(UInt8(ascii: "\n")) {
                connection.cancel()
            } else {
                receive(on: connection, after: received, then: complete)
            }
        }
    }
}

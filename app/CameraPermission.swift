// SPDX-License-Identifier: MIT

import AVFoundation
import Darwin
import Foundation
import Network

/// Answers the VMM on a private host socket when a guest starts reading video.
@MainActor
final class CameraPermission {
    let socketPath: String
    var qualityPath: String { directory + "/quality" }
    private let directory: String
    private let listener: NWListener
    private var prompt: Task<Bool, Never>?

    init() throws {
        var template = Array("/tmp/vfm-webcam.XXXXXX".utf8CString)
        guard let directory = template.withUnsafeMutableBufferPointer({ buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.directory = directory
        socketPath = directory + "/permission"
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: socketPath)
        do {
            listener = try NWListener(using: parameters)
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw error
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self else {
                    connection.cancel()
                    return
                }
                connection.start(queue: .main)
                let allowed = await self.authorize()
                connection.send(content: Data([allowed ? 1 : 0]), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        listener.start(queue: .main)
    }

    deinit {
        listener.cancel()
        try? FileManager.default.removeItem(atPath: directory)
    }

    func setQuality(_ value: String) throws {
        try Data(value.utf8).write(to: URL(fileURLWithPath: qualityPath), options: .atomic)
    }

    private func authorize() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            if let prompt { return await prompt.value }
            let request = Task { await AVCaptureDevice.requestAccess(for: .video) }
            prompt = request
            let allowed = await request.value
            prompt = nil
            return allowed
        default:
            return false
        }
    }
}

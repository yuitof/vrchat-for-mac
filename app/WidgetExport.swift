// SPDX-License-Identifier: MIT
import CoreServices
import CryptoKit
import Foundation
import WidgetKit

/// Counts the game's launches and copies the newest pictures for the widgets (ADR-0060).
final class WidgetExport: @unchecked Sendable {
    private static let maximumPictures = 30
    /// The largest picture of VRChat's camera, 8K, takes less.
    private static let maximumPictureBytes: off_t = 128 << 20
    private static let pictureTypes: Set = ["png", "jpg", "jpeg"]

    private let queue = DispatchQueue(label: "org.vfm.launcher.widgets", qos: .utility)
    /// Only used on `queue`.
    private var stream: FSEventStreamRef?
    private var folders: [String] = []

    func countLaunch(at date: Date = .now) {
        queue.async {
            do {
                try self.createFolders()
                // An unreadable file stays as it is: writing would lose the days in it.
                var launches = try WidgetData.launches()
                launches[WidgetData.day(date), default: 0] += 1
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(launches).write(to: WidgetData.launchesFile, options: .atomic)
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetData.launchesKind)
            } catch {
                NSLog("Could not count this launch for the widgets. %@", error.localizedDescription)
            }
        }
    }

    /// Copies the newest pictures now and whenever the folders change.
    func follow(_ folders: [String]) {
        queue.async {
            self.stopWatching()
            // The guest can write in these folders, but it cannot choose them. Links in the chosen
            // path are the user's, and later ones are not followed.
            self.folders = folders.compactMap { folder in
                guard let path = realpath(folder, nil) else { return nil }
                defer { free(path) }
                return String(cString: path)
            }
            self.copyPictures()
            self.watch()
        }
    }

    func stop() { queue.async { self.stopWatching() } }

    private func watch() {
        guard !folders.isEmpty else { return }
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        // The stream keeps the exporter while it is in use.
        context.retain = { info in
            info.map { UnsafeRawPointer(Unmanaged<WidgetExport>.fromOpaque($0).retain().toOpaque()) }
        }
        context.release = { info in info.map { Unmanaged<WidgetExport>.fromOpaque($0).release() } }
        guard let stream = FSEventStreamCreate(nil, { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<WidgetExport>.fromOpaque(info).takeUnretainedValue().copyPictures()
        }, &context, folders as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 3,
           FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)) else {
            NSLog("Could not watch the screenshots folders for the widgets.")
            return
        }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private func stopWatching() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func createFolders() throws {
        try FileManager.default.createDirectory(at: WidgetData.picturesFolder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func copyPictures() {
        do {
            try createFolders()
            let found = folders.flatMap(Self.pictures).sorted { $0.date > $1.date }
            var pictures: [WidgetData.Picture] = []
            for picture in found where pictures.count < Self.maximumPictures {
                if Self.copy(picture) { pictures.append(picture) }
            }
            guard pictures != WidgetData.pictures() else { return }
            try JSONEncoder().encode(pictures).write(to: WidgetData.picturesFile, options: .atomic)
            let kept = Set(pictures.map(\.file))
            for name in try FileManager.default.contentsOfDirectory(atPath: WidgetData.picturesFolder.path)
            where !kept.contains(name) {
                try? FileManager.default.removeItem(at: WidgetData.picturesFolder.appending(path: name))
            }
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetData.picturesKind)
        } catch {
            NSLog("Could not copy pictures for the widgets. %@", error.localizedDescription)
        }
    }

    /// The pictures in a screenshots folder and its months ("2026-12"), where the guest puts them.
    private static func pictures(in folder: String) -> [WidgetData.Picture] {
        let files = FileManager.default
        let root = URL(filePath: folder, directoryHint: .isDirectory)
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        func contents(_ url: URL) -> [URL] {
            (try? files.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? []
        }
        let top = contents(root)
        let months = top.filter { $0.lastPathComponent.range(of: "^[0-9]{4}-[0-9]{2}$", options: .regularExpression) != nil }
        return (top + months.flatMap(contents)).compactMap { url in
            let type = url.pathExtension.lowercased()
            guard pictureTypes.contains(type), let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, let date = values.contentModificationDate,
                  let size = values.fileSize, size > 0 else { return nil }
            // The same picture keeps its name, so it is copied once.
            let identity = SHA256.hash(data: Data("\(url.path)|\(size)|\(date.timeIntervalSince1970)".utf8))
            let name = identity.prefix(16).map { String(format: "%02x", $0) }.joined()
            return WidgetData.Picture(file: "\(name).\(type)", original: url.path, date: date)
        }
    }

    /// Only the sandboxed extension decodes the picture, because the guest wrote it. The copy is a
    /// clone, which takes no space, if the folder is on the same volume.
    private static func copy(_ picture: WidgetData.Picture) -> Bool {
        let destination = picture.copy.path
        if FileManager.default.fileExists(atPath: destination) { return true }
        let source = open(picture.original, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 else { return false }
        defer { close(source) }
        var info = stat()
        guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= maximumPictureBytes else { return false }
        let partial = destination + ".partial"
        unlink(partial)
        if fclonefileat(source, AT_FDCWD, partial, 0) != 0 {
            let output = open(partial, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard output >= 0 else { return false }
            defer { close(output) }
            guard fcopyfile(source, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
                unlink(partial)
                return false
            }
        }
        return rename(partial, destination) == 0
    }
}

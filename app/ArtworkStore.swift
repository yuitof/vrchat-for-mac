// SPDX-License-Identifier: MIT
import CryptoKit
import Foundation
import WidgetKit

/// Keeps the artworks in `WidgetData.artworksFolder` at the newest version: the app's or the one in the
/// project's repository, so that artworks can change without a release (ADR-0062).
enum ArtworkStore {
    private static let maximumArtworks = 200
    private static let maximumBytes = 8 << 20

    /// The files a list names have to be there and unchanged.
    private static func complete(_ folder: URL) -> WidgetData.ArtworkList? {
        guard let list = WidgetData.ArtworkList(in: folder) else { return nil }
        return list.artworks.allSatisfy { artwork in
            (try? Data(contentsOf: folder.appending(path: artwork.file))).map { matches($0, artwork) } ?? false
        } ? list : nil
    }

    private static func matches(_ data: Data, _ artwork: WidgetData.Artwork) -> Bool {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == artwork.sha256
    }

    /// Saves the app's artworks if they are newer or the saved ones are not complete.
    static func saveBundled() {
        guard let source = WidgetData.bundledArtworksFolder, let bundled = WidgetData.ArtworkList(in: source),
              complete(WidgetData.artworksFolder).map({ $0.version < bundled.version }) ?? true else { return }
        do {
            try replace { try FileManager.default.copyItem(at: source, to: $0) }
        } catch {
            NSLog("Could not save the artworks for the widgets. %@", error.localizedDescription)
        }
    }

    /// Downloads the repository's artworks if they are newer. Only in release builds, which name their
    /// repository, and not if the user turned the check for updates off (ADR-0033).
    static func fetch() async {
        guard let repository = ReleaseCheck.repository,
              UserDefaults.standard.object(forKey: "checkForUpdatesAtLaunch") as? Bool ?? true,
              let source = URL(string: "https://raw.githubusercontent.com/\(repository)/main/app/widgets/Artworks/")
        else { return }
        await fetch(from: source)
    }

    static func fetch(from source: URL) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        func download(_ name: String) async throws -> Data {
            let (data, response) = try await session.data(from: source.appending(path: name))
            guard (response as? HTTPURLResponse)?.statusCode ?? 200 == 200, data.count <= maximumBytes else {
                throw URLError(.badServerResponse)
            }
            return data
        }
        do {
            let data = try await download(WidgetData.ArtworkList.file)
            guard let list = WidgetData.ArtworkList(data), list.artworks.count <= maximumArtworks else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let saved = WidgetData.artworksFolder
            guard list.version > WidgetData.ArtworkList(in: saved)?.version ?? 0 else { return }
            var files = [WidgetData.ArtworkList.file: data, "CREDITS.md": try await download("CREDITS.md")]
            for artwork in list.artworks {
                if let file = try? Data(contentsOf: saved.appending(path: artwork.file)), matches(file, artwork) {
                    files[artwork.file] = file
                } else {
                    let file = try await download(artwork.file)
                    guard matches(file, artwork) else { throw CocoaError(.fileReadCorruptFile) }
                    files[artwork.file] = file
                }
            }
            try replace { folder in
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                for (name, data) in files { try data.write(to: folder.appending(path: name)) }
            }
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetData.picturesKind)
        } catch {
            // The artworks already there stay.
            NSLog("Could not update the artworks. %@", error.localizedDescription)
        }
    }

    /// The new folder takes the place of the old one only when it is complete.
    private static func replace(_ write: (URL) throws -> Void) throws {
        let files = FileManager.default
        try files.createDirectory(at: WidgetData.folder, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let new = WidgetData.folder.appending(path: ".Artworks-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: new) }
        try write(new)
        if files.fileExists(atPath: WidgetData.artworksFolder.path) {
            _ = try files.replaceItemAt(WidgetData.artworksFolder, withItemAt: new)
        } else {
            try files.moveItem(at: new, to: WidgetData.artworksFolder)
        }
    }
}

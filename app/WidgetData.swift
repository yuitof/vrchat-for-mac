// SPDX-License-Identifier: MIT
import Foundation

/// What the launcher and the viewer write for the widgets (ADR-0060, ADR-0062). The extension's sandbox
/// can read this folder and nothing else of the user's.
enum WidgetData {
    static let picturesKind = "Pictures"
    static let playTimeKind = "PlayTime"
    /// The scheme of a picture's or an artwork's link. No app registers it, so web pages cannot open it.
    static let pictureScheme = "vfm-picture"

    static let folder: URL = {
        // In the extension, FileManager's home folder is its container.
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(filePath: home, directoryHint: .isDirectory)
            .appending(path: "Library/Application Support/VRChat for Mac/Widgets", directoryHint: .isDirectory)
    }()
    static let picturesFolder = folder.appending(path: "Pictures", directoryHint: .isDirectory)
    static let artworksFolder = folder.appending(path: "Artworks", directoryHint: .isDirectory)
    static let picturesFile = folder.appending(path: "pictures.json")
    static let settingsFile = folder.appending(path: "settings.json")
    static let playTimeFile = folder.appending(path: "play-time.json")

    /// A copy of a recent picture, so the widgets need no access to the folder the user chose.
    struct Picture: Codable, Equatable {
        /// The copy's name in `picturesFolder`.
        var file: String
        var original: String
        var date: Date

        var copy: URL { WidgetData.picturesFolder.appending(path: file) }
        var link: URL? { URL(string: "\(WidgetData.pictureScheme):\(file)") }
    }

    /// A photo by a VRChat player. Credits and license: app/widgets/Artworks/CREDITS.md.
    struct Artwork: Codable, Equatable, Identifiable {
        /// On Knowbody Online, and the name of the file.
        var id: String
        var photographer: String
        /// Of the file.
        var sha256: String

        var file: String { "\(id).jpg" }
        var page: URL? { URL(string: "https://knowbody.online/image/\(id)") }
        var link: URL? { URL(string: "\(WidgetData.pictureScheme):artwork/\(id)") }
        /// The list can come from the network, and `id` becomes a file name.
        var isValid: Bool {
            id.range(of: "^[A-Za-z0-9]{1,32}$", options: .regularExpression) != nil && (1...64).contains(photographer.count)
        }
    }

    /// `artworks.json`, beside the photos.
    struct ArtworkList: Codable {
        static let file = "artworks.json"
        /// A higher one replaces the list the user has.
        var version: Int
        var artworks: [Artwork]

        init?(_ data: Data) {
            guard let list = try? JSONDecoder().decode(ArtworkList.self, from: data), !list.artworks.isEmpty,
                  list.artworks.allSatisfy(\.isValid) else { return nil }
            self = list
        }

        init?(in folder: URL) {
            guard let data = try? Data(contentsOf: folder.appending(path: Self.file)) else { return nil }
            self.init(data)
        }
    }

    /// The artworks in the app: in the extension's own resources, seen from the extension, the launcher
    /// (which contains it) or the viewer (which the launcher contains too).
    static let bundledArtworksFolder: URL? = {
        let own = Bundle.main.resourceURL?.appending(path: "Artworks", directoryHint: .isDirectory)
        let inExtension = "Contents/PlugIns/VRChatWidgets.appex/Contents/Resources/Artworks"
        return ([own] + [Bundle.main.bundleURL, launcherURL].map { $0.appending(path: inExtension, directoryHint: .isDirectory) })
            .compactMap(\.self).first { FileManager.default.fileExists(atPath: $0.path) }
    }()

    /// VRChat.app, seen from the viewer in its Contents/Helpers.
    static let launcherURL = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    /// The saved artworks, which can be newer than the app, or else the app's.
    static func artworks() -> (folder: URL, list: [Artwork]) {
        for folder in [artworksFolder, bundledArtworksFolder].compactMap(\.self) {
            if let list = ArtworkList(in: folder) { return (folder, list.artworks) }
        }
        return (artworksFolder, [])
    }

    /// What the user chose for the picture widget in the viewer.
    struct Settings: Codable, Equatable {
        enum Source: String, Codable, CaseIterable { case both, screenshots, artwork }
        enum Order: String, Codable, CaseIterable { case newest, random }
        /// In minutes. macOS does not promise to redraw a widget more often than the shortest.
        static let intervals = 5...(23 * 60 + 59)

        var source = Source.both
        /// Only of screenshots alone.
        var order = Order.newest
        /// Until the next picture, in minutes.
        var interval = 60
        /// False keeps one picture.
        var changes = true
        /// That picture if the user chose one: an artwork's `id` or a screenshot's path.
        var kept: String?
        /// When the user chose this. The newest screenshot comes first from then on.
        var saved = Date.distantPast

        static func load() -> Settings {
            guard let data = try? Data(contentsOf: settingsFile),
                  let settings = try? JSONDecoder().decode(Settings.self, from: data),
                  intervals.contains(settings.interval) else { return Settings() }
            return settings
        }

        func save() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var settings = self
            settings.saved = .now
            try JSONEncoder().encode(settings).write(to: settingsFile, options: .atomic)
        }
    }

    /// Newest first.
    static func pictures() -> [Picture] {
        (try? JSONDecoder().decode([Picture].self, from: Data(contentsOf: picturesFile))) ?? []
    }

    /// The seconds the game was open, by day ("2026-12-26"). Empty if it never was.
    static func playTime() throws -> [String: Int] {
        do {
            return try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: playTimeFile))
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
    }

    /// The day in the time zone of the Mac at that time. A later change of time zone moves nothing.
    static func day(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

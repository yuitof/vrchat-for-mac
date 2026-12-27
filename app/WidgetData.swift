// SPDX-License-Identifier: MIT
import Foundation

/// What the launcher writes for the widgets (ADR-0060). The extension's sandbox can read this folder
/// and nothing else of the user's.
enum WidgetData {
    static let picturesKind = "Pictures"
    static let playTimeKind = "PlayTime"
    /// The scheme of a picture's or an artwork's link. No app registers it, so web pages and other apps cannot open it.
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
    struct Artwork: Equatable {
        /// On Knowbody Online, and the name of the file.
        var id: String
        var photographer: String

        var page: URL? { URL(string: "https://knowbody.online/image/\(id)") }
        var link: URL? { URL(string: "\(WidgetData.pictureScheme):artwork/\(id)") }
    }

    static let artworks = [
        Artwork(id: "7KA6K", photographer: "HeliusRift"), Artwork(id: "7KaFN", photographer: "HeliusRift"),
        Artwork(id: "7KbiR", photographer: "HeliusRift"), Artwork(id: "7KSzI", photographer: "HeliusRift"),
        Artwork(id: "7KtXP", photographer: "HeliusRift"), Artwork(id: "WboJt", photographer: "HeliusRift"),
        Artwork(id: "WCNri", photographer: "Solo"), Artwork(id: "WWcTI", photographer: "Solo"),
        Artwork(id: "W72e2", photographer: "ASHWOLF3"), Artwork(id: "W73ey", photographer: "ASHWOLF3"),
        Artwork(id: "W76NY", photographer: "ASHWOLF3"), Artwork(id: "W7dXl", photographer: "ASHWOLF3"),
        Artwork(id: "W7rU9", photographer: "ASHWOLF3"), Artwork(id: "5RHFI", photographer: "Hallow O' Kin"),
        Artwork(id: "WPOF9", photographer: "Hallow O' Kin"), Artwork(id: "2zAZO", photographer: "santirovi"),
        Artwork(id: "FThsO", photographer: "santirovi"), Artwork(id: "LqzhA", photographer: "Maple_syrup7"),
        Artwork(id: "WWMSN", photographer: "Maple_syrup7"), Artwork(id: "L5sIX", photographer: "Hecka"),
    ]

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

// SPDX-License-Identifier: MIT
import Foundation

/// The user's VRChat pictures. The guest writes them, so neither the launcher nor the viewer decodes them.
struct Screenshot: Identifiable, Equatable {
    var url: URL
    var modified: Date
    var size: Int
    /// From the name that VRChat gives it, or else the file's date.
    var taken: Date

    var id: String { url.path }

    static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Pictures/VRChat", directoryHint: .isDirectory).path

    /// The default folder, the saved one and those the user chose in the launcher's panel, if they
    /// still exist.
    static func folders(_ preferences: UserDefaults) -> [String] {
        let saved = preferences.string(forKey: "screenshotsFolder") ?? defaultFolder
        let chosen = preferences.stringArray(forKey: "screenshotsFolders") ?? []
        let others = chosen.filter { folder in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        return ([defaultFolder] + (others.contains(saved) ? [] : [saved]) + others)
            .reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// The guest can write in these folders, but it cannot choose them. Links in the chosen path are
    /// the user's, and later ones are not followed.
    static func resolve(_ folders: [String]) -> [String] {
        folders.compactMap { folder in
            guard let path = realpath(folder, nil) else { return nil }
            defer { free(path) }
            return String(cString: path)
        }
    }

    /// The pictures in resolved folders and their months ("2026-12"), where the guest puts them.
    /// Newest first.
    static func list(in folders: [String]) -> [Screenshot] {
        let types: Set = ["png", "jpg", "jpeg"]
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        func contents(_ url: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                          options: .skipsHiddenFiles)) ?? []
        }
        let names = DateFormatter()
        names.locale = Locale(identifier: "en_US_POSIX")
        names.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return folders.flatMap { folder in
            let top = contents(URL(filePath: folder, directoryHint: .isDirectory))
            let months = top.filter { $0.lastPathComponent.range(of: "^[0-9]{4}-[0-9]{2}$", options: .regularExpression) != nil }
            return top + months.flatMap(contents)
        }.compactMap { url in
            guard types.contains(url.pathExtension.lowercased()), let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, let modified = values.contentModificationDate,
                  let size = values.fileSize, size > 0 else { return nil }
            let name = url.lastPathComponent
            let taken = name.range(of: "[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}", options: .regularExpression)
                .flatMap { names.date(from: String(name[$0])) }
            return Screenshot(url: url, modified: modified, size: size, taken: taken ?? modified)
        }.sorted { $0.taken > $1.taken }
    }
}

// SPDX-License-Identifier: MIT
//
// Finds out at launch whether a newer release exists (ADR-0033). Only release builds name the
// repository they update from (VFMUpdateRepository in Info.plist, set by scripts/build-app.sh), so
// builds from source never replace themselves.

import Foundation

enum ReleaseCheck {
    /// The repository whose releases update this app (owner/name), or nil for builds from source.
    static var repository: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "VFMUpdateRepository") as? String,
              value.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// The version of the repository's latest release (without the leading "v"), read from where
    /// github.com/OWNER/NAME/releases/latest redirects to. That page has no API rate limit.
    /// Nil when offline, slow or the answer is unexpected: the launch then goes on as usual.
    static func latestVersion(of repository: String, timeout: TimeInterval = 8) async -> String? {
        guard let url = URL(string: "https://github.com/\(repository)/releases/latest") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "HEAD"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: request, delegate: StopAtRedirect()),
              let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location") else { return nil }
        return version(fromReleaseLocation: location, repository: repository)
    }

    /// "https://github.com/OWNER/NAME/releases/tag/v1.2.3" → "1.2.3". A repository without
    /// releases redirects to its release list instead, which gives nil.
    static func version(fromReleaseLocation location: String, repository: String) -> String? {
        guard let url = URL(string: location), url.host == "github.com" else { return nil }
        let components = url.pathComponents
        guard components.count == 6,
              "\(components[1])/\(components[2])".lowercased() == repository.lowercased(),
              components[3] == "releases", components[4] == "tag" else { return nil }
        let tag = components[5]
        guard tag.range(of: #"^v[0-9]+(\.[0-9]+){0,3}$"#, options: .regularExpression) != nil else { return nil }
        return String(tag.dropFirst())
    }

    /// Compares dotted numeric versions: 0.1.10 is newer than 0.1.9, and 0.2 equals 0.2.0.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        func numbers(_ version: String) -> [Int]? {
            let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            return parts.contains(nil) || parts.isEmpty ? nil : parts.compactMap { $0 }
        }
        guard let new = numbers(candidate), let old = numbers(current) else { return false }
        for index in 0..<max(new.count, old.count) {
            let (a, b) = (index < new.count ? new[index] : 0, index < old.count ? old[index] : 0)
            if a != b { return a > b }
        }
        return false
    }

    /// Keeps the redirect response so its Location can be read.
    private final class StopAtRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }
}

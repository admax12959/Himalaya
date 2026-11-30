public import Foundation

public struct DiscoveredApp: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let bundleIdentifier: String?
    public let version: String?

    public init(name: String, path: String, bundleIdentifier: String?, version: String?) {
        self.name = name
        self.path = path
        self.bundleIdentifier = bundleIdentifier
        self.version = version
    }

    public var url: URL {
        URL(fileURLWithPath: path, isDirectory: true)
    }
}

public enum AppDiscovery {
    public static func defaultSearchDirectories() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent("Applications", isDirectory: true),
            URL(fileURLWithPath: "/Applications", isDirectory: true)
        ]
    }

    /// Scans `~/Applications` and `/Applications` (or custom directories) for Antigravity installations.
    public static func discoverAntigravityApps(
        in directories: [URL]? = nil,
        appBundleNames: [String] = ["Antigravity.app"]
    ) -> [DiscoveredApp] {
        let searchDirs = directories ?? defaultSearchDirectories()
        let fm = FileManager.default
        var results: [DiscoveredApp] = []
        var seenPaths: Set<String> = []

        for dir in searchDirs {
            for bundleName in appBundleNames {
                let candidate = dir.appendingPathComponent(bundleName, isDirectory: true).standardizedFileURL
                guard !seenPaths.contains(candidate.path) else { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
                let plistURL = candidate.appendingPathComponent("Contents/Info.plist")
                guard fm.fileExists(atPath: plistURL.path) else { continue }
                seenPaths.insert(candidate.path)

                let bundle = Bundle(url: candidate)
                let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? candidate.deletingPathExtension().lastPathComponent
                let bundleId = bundle?.bundleIdentifier
                let version = (bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String)

                results.append(
                    DiscoveredApp(
                        name: name,
                        path: candidate.path,
                        bundleIdentifier: bundleId,
                        version: version
                    )
                )
            }
        }
        return results
    }
}

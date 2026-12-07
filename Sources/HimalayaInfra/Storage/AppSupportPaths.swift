public import Foundation
import Darwin

public struct AppSupportPaths: Sendable, Equatable {
    public let rootURL: URL

    public init(rootURL: URL? = nil) {
        let fm = FileManager.default
        let realAppSupport = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Himalaya", isDirectory: true)
            .standardizedFileURL

        self.rootURL = (rootURL ?? realAppSupport).standardizedFileURL
    }

    public var preferencesURL: URL {
        rootURL.appendingPathComponent("preferences.json", isDirectory: false)
    }

    public var configURL: URL {
        rootURL.appendingPathComponent("config.json", isDirectory: false)
    }

    public var proxyProfilesURL: URL {
        rootURL.appendingPathComponent("proxy-profiles.json", isDirectory: false)
    }

    public var proxySentinelHistoryURL: URL {
        rootURL.appendingPathComponent("proxy-sentinel-history.json", isDirectory: false)
    }

    public var managedSessionsURL: URL {
        rootURL.appendingPathComponent("managed-sessions.json", isDirectory: false)
    }

    public var logsDirectoryURL: URL {
        rootURL.appendingPathComponent("logs", isDirectory: true)
    }

    public var appLogURL: URL {
        logsDirectoryURL.appendingPathComponent("himalaya.log", isDirectory: false)
    }

    // MARK: - App Updates layout

    public var updatesDirectoryURL: URL {
        rootURL.appendingPathComponent("updates", isDirectory: true)
    }

    public var updateCacheURL: URL {
        updatesDirectoryURL.appendingPathComponent("release-cache.json", isDirectory: false)
    }

    public var updateStagingDirectoryURL: URL {
        updatesDirectoryURL.appendingPathComponent("staged", isDirectory: true)
    }

    public var updateStagedManifestURL: URL {
        updateStagingDirectoryURL.appendingPathComponent("staged-manifest.json", isDirectory: false)
    }

    public var updateSwapScriptsDirectoryURL: URL {
        updatesDirectoryURL.appendingPathComponent("swap-scripts", isDirectory: true)
    }

    public var updateLastSwapLogURL: URL {
        updatesDirectoryURL.appendingPathComponent("last-swap.log", isDirectory: false)
    }

    public var updateLastSwapErrorURL: URL {
        updatesDirectoryURL.appendingPathComponent("last-swap-error.txt", isDirectory: false)
    }

    public func ensureBaseDirectories() throws {
        let fm = FileManager.default
        let dirs = [
            rootURL,
            logsDirectoryURL,
            updatesDirectoryURL,
            updateStagingDirectoryURL,
            updateSwapScriptsDirectoryURL
        ]
        for dir in dirs {
            try AtomicFileStore.rejectIfSymlink(at: dir)
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try AtomicFileStore.rejectIfSymlink(at: dir)
            if chmod(dir.path, 0o700) != 0 {
                throw AtomicFileStoreError.writeFailed(errno, dir.path)
            }
        }
    }
}

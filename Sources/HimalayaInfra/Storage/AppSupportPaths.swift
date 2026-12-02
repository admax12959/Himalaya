public import Foundation
import Darwin

public struct AppSupportPaths: Sendable, Equatable {
    public let rootURL: URL
    public let launchAgentsDirectoryURL: URL
    public let isSystemLaunchAgentsScope: Bool

    public static let singBoxLaunchAgentLabel = "dev.himalaya.singbox"

    public init(
        rootURL: URL? = nil,
        launchAgentsDirectoryURL: URL? = nil
    ) {
        let fm = FileManager.default
        let realAppSupport = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Himalaya", isDirectory: true)
            .standardizedFileURL
        let realLaunchAgents = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .standardizedFileURL

        let resolvedRoot = (rootURL ?? realAppSupport).standardizedFileURL
        let resolvedLaunchAgents = (launchAgentsDirectoryURL ?? (rootURL == nil ? realLaunchAgents : resolvedRoot.appendingPathComponent("LaunchAgents", isDirectory: true))).standardizedFileURL

        self.rootURL = resolvedRoot
        self.launchAgentsDirectoryURL = resolvedLaunchAgents
        self.isSystemLaunchAgentsScope = (resolvedRoot == realAppSupport && resolvedLaunchAgents == realLaunchAgents)
    }

    public var preferencesURL: URL {
        rootURL.appendingPathComponent("preferences.json", isDirectory: false)
    }

    public var configURL: URL {
        rootURL.appendingPathComponent("config.json", isDirectory: false)
    }

    public var proxyEnvURL: URL {
        rootURL.appendingPathComponent("proxy.env", isDirectory: false)
    }

    public var runtimeDirectoryURL: URL {
        rootURL.appendingPathComponent("runtime", isDirectory: true)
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

    public func runtimeAppURL(appName: String = "Antigravity.app") -> URL {
        runtimeDirectoryURL.appendingPathComponent(appName, isDirectory: true)
    }

    // MARK: - Managed sing-box layout

    public var singBoxRootURL: URL {
        rootURL.appendingPathComponent("sing-box", isDirectory: true)
    }

    public var singBoxBinDirectoryURL: URL {
        singBoxRootURL.appendingPathComponent("bin", isDirectory: true)
    }

    public var singBoxBinaryURL: URL {
        singBoxBinDirectoryURL.appendingPathComponent("sing-box", isDirectory: false)
    }

    public var singBoxConfigDirectoryURL: URL {
        singBoxRootURL.appendingPathComponent("config", isDirectory: true)
    }

    public var singBoxConfigURL: URL {
        singBoxConfigDirectoryURL.appendingPathComponent("config.json", isDirectory: false)
    }

    public var singBoxLastGoodConfigURL: URL {
        singBoxConfigDirectoryURL.appendingPathComponent("config.last-good.json", isDirectory: false)
    }

    public var singBoxProfileURL: URL {
        singBoxRootURL.appendingPathComponent("profile.json", isDirectory: false)
    }

    public var singBoxRunDirectoryURL: URL {
        singBoxRootURL.appendingPathComponent("run", isDirectory: true)
    }

    public var singBoxLogURL: URL {
        singBoxRunDirectoryURL.appendingPathComponent("sing-box.log", isDirectory: false)
    }

    public var singBoxRotatedLogURL: URL {
        singBoxRunDirectoryURL.appendingPathComponent("sing-box.log.1", isDirectory: false)
    }

    public var singBoxPIDURL: URL {
        singBoxRunDirectoryURL.appendingPathComponent("sing-box.pid", isDirectory: false)
    }

    public var singBoxAutostartPausedURL: URL {
        singBoxRunDirectoryURL.appendingPathComponent("autostart-paused", isDirectory: false)
    }

    public var singBoxLaunchAgentPlistURL: URL {
        launchAgentsDirectoryURL.appendingPathComponent("\(Self.singBoxLaunchAgentLabel).plist", isDirectory: false)
    }

    public func ensureBaseDirectories() throws {
        let fm = FileManager.default
        let dirs = [
            rootURL,
            runtimeDirectoryURL,
            logsDirectoryURL,
            updatesDirectoryURL,
            updateStagingDirectoryURL,
            updateSwapScriptsDirectoryURL,
            singBoxRootURL,
            singBoxBinDirectoryURL,
            singBoxConfigDirectoryURL,
            singBoxRunDirectoryURL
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

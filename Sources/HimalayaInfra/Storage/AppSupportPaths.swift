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

    // MARK: - Compute (Colab Pipeline) layout

    public var computeDirectoryURL: URL {
        rootURL.appendingPathComponent("compute", isDirectory: true)
    }

    public var computeAccountsDirectoryURL: URL {
        computeDirectoryURL.appendingPathComponent("accounts", isDirectory: true)
    }

    public var computeSecretsFileURL: URL {
        computeDirectoryURL.appendingPathComponent("secrets.json", isDirectory: false)
    }

    public var computeHistoryFileURL: URL {
        computeDirectoryURL.appendingPathComponent("history.json", isDirectory: false)
    }

    public var computeAgentBindingsFileURL: URL {
        computeDirectoryURL.appendingPathComponent("agent-bindings.json", isDirectory: false)
    }

    /// Returns the isolated per-account directory under `compute/accounts/<accountID>`.
    /// Rejects empty IDs, traversal components, path separators, and control characters fail-closed.
    public func computeAccountDirectoryURL(accountID: String) throws -> URL {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              trimmed.count <= 128,
              trimmed.unicodeScalars.allSatisfy({ scalar in
                  (scalar >= "a" && scalar <= "z")
                      || (scalar >= "A" && scalar <= "Z")
                      || (scalar >= "0" && scalar <= "9")
                      || scalar == "-"
                      || scalar == "_"
                      || scalar == "."
              }),
              !trimmed.contains("..")
        else {
            throw AtomicFileStoreError.nonRegularFileRejected("invalid-account-id")
        }
        return computeAccountsDirectoryURL.appendingPathComponent(trimmed, isDirectory: true)
    }

    /// Returns the isolated `--config` state file URL for a single Colab account.
    public func computeAccountStateFileURL(accountID: String) throws -> URL {
        try computeAccountDirectoryURL(accountID: accountID)
            .appendingPathComponent("colab-state.json", isDirectory: false)
    }

    /// Ensures a single account directory exists with `0o700` permissions and zero symlink traversal.
    public func ensureComputeAccountDirectory(accountID: String) throws -> URL {
        let accountDir = try computeAccountDirectoryURL(accountID: accountID)
        try ensureBaseDirectories()
        try AtomicFileStore.rejectIfSymlink(at: accountDir)
        try FileManager.default.createDirectory(
            at: accountDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try AtomicFileStore.rejectIfSymlink(at: accountDir)
        if chmod(accountDir.path, 0o700) != 0 {
            throw AtomicFileStoreError.writeFailed(errno, accountDir.path)
        }
        return accountDir
    }

    public func ensureBaseDirectories() throws {
        let fm = FileManager.default
        let dirs = [
            rootURL,
            logsDirectoryURL,
            updatesDirectoryURL,
            updateStagingDirectoryURL,
            updateSwapScriptsDirectoryURL,
            computeDirectoryURL,
            computeAccountsDirectoryURL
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

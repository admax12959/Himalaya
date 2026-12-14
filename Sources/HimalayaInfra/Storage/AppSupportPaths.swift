public import Foundation
import CryptoKit
import Darwin

public enum AppSupportPathsError: Error, Sendable, Equatable, LocalizedError {
    case invalidAccountID(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAccountID(let raw):
            return "Invalid compute account identifier: \(raw)"
        }
    }
}

public struct AppSupportPaths: Sendable, Equatable {
    private static let caseDisambiguationMarker = "--cs-"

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

    /// Local same-UID Unix domain socket for the embedded MCP control plane.
    public var mcpSocketURL: URL {
        rootURL.appendingPathComponent("mcp.sock", isDirectory: false)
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

    /// Returns the isolated per-account directory under `compute/accounts/<directoryName>`.
    /// Rejects empty IDs, leading/trailing whitespace, traversal components, path separators,
    /// and control characters fail-closed with `AppSupportPathsError.invalidAccountID`, and
    /// disambiguates mixed-case IDs so distinct IDs never collide on case-insensitive APFS.
    public func computeAccountDirectoryURL(accountID: String) throws -> URL {
        guard !accountID.isEmpty,
              accountID == accountID.trimmingCharacters(in: .whitespacesAndNewlines),
              accountID != ".",
              accountID != "..",
              accountID.count <= 128,
              accountID.unicodeScalars.allSatisfy({ scalar in
                  (scalar >= "a" && scalar <= "z")
                      || (scalar >= "A" && scalar <= "Z")
                      || (scalar >= "0" && scalar <= "9")
                      || scalar == "-"
                      || scalar == "_"
                      || scalar == "."
              }),
              !accountID.contains("..")
        else {
            throw AppSupportPathsError.invalidAccountID(accountID)
        }

        let directoryName = Self.caseSafeDirectoryComponent(for: accountID)
        return computeAccountsDirectoryURL.appendingPathComponent(directoryName, isDirectory: true)
    }

    private static func caseSafeDirectoryComponent(for accountID: String) -> String {
        let hasUppercase = accountID.utf8.contains { $0 >= 0x41 && $0 <= 0x5A }
        if !hasUppercase && !accountID.contains(caseDisambiguationMarker) {
            return accountID
        }
        let digest = SHA256.hash(data: Data(accountID.utf8))
        let hex16 = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let suffix = "\(caseDisambiguationMarker)\(hex16)"
        let maxPrefixCount = max(1, 128 - suffix.count)
        let lowerPrefix = String(accountID.lowercased().prefix(maxPrefixCount))
        return "\(lowerPrefix)\(suffix)"
    }

    /// Returns the isolated `--config` state file URL for a single Colab account.
    public func computeAccountStateFileURL(accountID: String) throws -> URL {
        try computeAccountDirectoryURL(accountID: accountID)
            .appendingPathComponent("colab-state.json", isDirectory: false)
    }

    /// Ensures a single account directory exists with `0o700` permissions and zero symlink traversal.
    public func ensureComputeAccountDirectory(accountID: String) throws -> URL {
        let accountDir = try computeAccountDirectoryURL(accountID: accountID)
        try ensureComputeDirectories()
        try Self.ensureDirectoryList([accountDir])
        return accountDir
    }

    /// Ensures ONLY the Compute directory hierarchy (`rootURL`, `compute/`, `compute/accounts/`) exists
    /// with `0o700` permissions so unrelated `updates` or `logs` directory faults cannot block Compute.
    public func ensureComputeDirectories() throws {
        try Self.ensureDirectoryList([
            rootURL,
            computeDirectoryURL,
            computeAccountsDirectoryURL
        ])
    }

    public func ensureBaseDirectories() throws {
        try Self.ensureDirectoryList([
            rootURL,
            logsDirectoryURL,
            updatesDirectoryURL,
            updateStagingDirectoryURL,
            updateSwapScriptsDirectoryURL,
            computeDirectoryURL,
            computeAccountsDirectoryURL
        ])
    }

    private static func ensureDirectoryList(_ dirs: [URL]) throws {
        let fm = FileManager.default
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

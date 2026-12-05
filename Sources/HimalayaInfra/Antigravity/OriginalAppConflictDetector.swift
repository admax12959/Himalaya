public import Foundation
import AppKit
import Darwin

/// Read-only value snapshot of a running macOS application used for single-instance conflict detection.
public struct RunningAppSnapshot: Sendable, Equatable, Hashable {
    public let pid: Int32
    public let bundleIdentifier: String?
    public let bundleURL: URL?
    public let executableURL: URL?
    public let isTerminated: Bool

    public init(
        pid: Int32,
        bundleIdentifier: String? = nil,
        bundleURL: URL? = nil,
        executableURL: URL? = nil,
        isTerminated: Bool = false
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.executableURL = executableURL
        self.isTerminated = isTerminated
    }
}

/// Signal source that detected an external running Antigravity instance.
public enum OriginalAppConflictSource: String, Sendable, Equatable, Hashable {
    case runningApplication
    case singletonLock
}

/// Structured detail describing a conflicting external Antigravity process.
public struct OriginalAppConflictDetail: Sendable, Equatable, Hashable {
    public let pid: Int32
    public let source: OriginalAppConflictSource
    public let bundleIdentifier: String?
    public let bundlePath: String?
    public let lockTarget: String?

    public init(
        pid: Int32,
        source: OriginalAppConflictSource,
        bundleIdentifier: String? = nil,
        bundlePath: String? = nil,
        lockTarget: String? = nil
    ) {
        self.pid = pid
        self.source = source
        self.bundleIdentifier = bundleIdentifier
        self.bundlePath = bundlePath
        self.lockTarget = lockTarget
    }

    public var summary: String {
        switch source {
        case .runningApplication:
            let label = bundlePath ?? bundleIdentifier ?? "Antigravity.app"
            return "PID \(pid) (\(label))"
        case .singletonLock:
            return "SingletonLock PID \(pid)"
        }
    }
}

/// Explicit single-instance conflict inspection outcome (zero loose boolean flags).
public struct OriginalAppConflictResult: Sendable, Equatable, Hashable {
    public enum Status: Sendable, Equatable, Hashable {
        case clear
        case managedInstanceRunning(pid: Int32)
        case externalConflict(OriginalAppConflictDetail)
    }

    public let status: Status

    public init(status: Status) {
        self.status = status
    }

    public static let clear = OriginalAppConflictResult(status: .clear)

    public static func managedInstanceRunning(pid: Int32) -> OriginalAppConflictResult {
        OriginalAppConflictResult(status: .managedInstanceRunning(pid: pid))
    }

    public static func externalConflict(_ detail: OriginalAppConflictDetail) -> OriginalAppConflictResult {
        OriginalAppConflictResult(status: .externalConflict(detail))
    }

    public var hasConflict: Bool {
        if case .externalConflict = status {
            return true
        }
        return false
    }

    public var conflictDetail: OriginalAppConflictDetail? {
        if case .externalConflict(let detail) = status {
            return detail
        }
        return nil
    }

    public var managedRunningPID: Int32? {
        if case .managedInstanceRunning(let pid) = status {
            return pid
        }
        return nil
    }
}

/// Strictly read-only single-instance conflict detector for original `Antigravity.app`.
///
/// Hard Host Safety guarantees (`AGENTS.md`):
/// - Strictly read-only: NEVER deletes, creates, or modifies `SingletonLock`.
/// - NEVER terminates or signals any process (only probes liveness via `kill(pid, 0)`).
/// - Requires explicit dependency injection in `init(...)` so unit tests, E2E tests, and
///   `--gui-smoke` remain 100% isolated from host processes; production uses `.live()`.
public struct OriginalAppConflictDetector: Sendable {
    public typealias RunningAppsProvider = @Sendable () -> [RunningAppSnapshot]
    public typealias PIDAliveChecker = @Sendable (Int32) -> Bool

    public static var defaultSingletonLockURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Antigravity/SingletonLock", isDirectory: false)
            .standardizedFileURL
    }

    public let singletonLockURL: URL
    private let runningAppsProvider: RunningAppsProvider
    private let isPIDAlive: PIDAliveChecker

    public init(
        singletonLockURL: URL,
        runningAppsProvider: @escaping RunningAppsProvider,
        isPIDAlive: @escaping PIDAliveChecker = OriginalAppConflictDetector.liveIsPIDAlive
    ) {
        self.singletonLockURL = singletonLockURL.standardizedFileURL
        self.runningAppsProvider = runningAppsProvider
        self.isPIDAlive = isPIDAlive
    }

    /// Production configuration reading live macOS running applications and Antigravity's
    /// `SingletonLock` symlink strictly in read-only mode.
    public static func live() -> OriginalAppConflictDetector {
        OriginalAppConflictDetector(
            singletonLockURL: defaultSingletonLockURL,
            runningAppsProvider: liveRunningApplications,
            isPIDAlive: liveIsPIDAlive
        )
    }

    /// Captures a read-only snapshot of currently running macOS applications via `NSWorkspace`.
    public static func liveRunningApplications() -> [RunningAppSnapshot] {
        NSWorkspace.shared.runningApplications.map { app in
            RunningAppSnapshot(
                pid: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier,
                bundleURL: app.bundleURL,
                executableURL: app.executableURL,
                isTerminated: app.isTerminated
            )
        }
    }

    /// Probes whether `pid` is currently alive using `kill(pid, 0)` (zero signals delivered).
    public static func liveIsPIDAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    /// Read-only liveness check routed through this detector's injected `isPIDAlive` seam
    /// so tests never probe real host PIDs.
    public func isPIDRunning(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return isPIDAlive(pid)
    }

    /// Parses the trailing PID from a Chromium/Electron `SingletonLock` symlink target (`<host>-<pid>`).
    public static func parseSingletonLockPID(from target: String) -> Int32? {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dashIdx = trimmed.lastIndex(of: "-") else {
            return nil
        }
        let pidSlice = trimmed[trimmed.index(after: dashIdx)...]
        guard let pid = Int32(pidSlice), pid > 0 else {
            return nil
        }
        return pid
    }

    /// Convenience inspection accepting a `DiscoveredApp`.
    public func detect(
        source: DiscoveredApp?,
        managedPID: Int32? = nil
    ) -> OriginalAppConflictResult {
        detect(
            sourceAppURL: source?.url,
            bundleIdentifier: source?.bundleIdentifier,
            managedPID: managedPID
        )
    }

    /// Inspects running applications and `SingletonLock` strictly read-only to distinguish:
    /// - `.clear`: no Antigravity instance is running;
    /// - `.managedInstanceRunning(pid:)`: only the Himalaya-tracked direct-launch PID is running;
    /// - `.externalConflict(_:)`: an unmanaged external original instance is active.
    public func detect(
        sourceAppURL: URL? = nil,
        bundleIdentifier: String? = nil,
        managedPID: Int32? = nil
    ) -> OriginalAppConflictResult {
        let validManagedPID: Int32? = managedPID.flatMap { $0 > 0 ? $0 : nil }
        let normalizedSourcePath = sourceAppURL.map(Self.normalizedComparisonPath)
        let sourceBundle = sourceAppURL.flatMap { Bundle(url: $0) }
        let normalizedExecutablePath = sourceBundle?.executableURL.map(Self.normalizedComparisonPath)

        let effectiveBundleID: String? = {
            if let explicit = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let fromBundle = sourceBundle?.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !fromBundle.isEmpty {
                return fromBundle
            }
            return nil
        }()

        var sawManagedRunning = false

        // 1. Inspect running applications snapshot (read-only)
        let runningApps = runningAppsProvider()
        for app in runningApps where !app.isTerminated && app.pid > 0 {
            let matchesTarget = Self.matchesTargetApp(
                snapshot: app,
                normalizedSourcePath: normalizedSourcePath,
                normalizedExecutablePath: normalizedExecutablePath,
                effectiveBundleID: effectiveBundleID
            )
            guard matchesTarget else { continue }

            if let validManagedPID, app.pid == validManagedPID {
                sawManagedRunning = true
                continue
            }

            return .externalConflict(
                OriginalAppConflictDetail(
                    pid: app.pid,
                    source: .runningApplication,
                    bundleIdentifier: app.bundleIdentifier,
                    bundlePath: app.bundleURL?.standardizedFileURL.path
                )
            )
        }

        // 2. Inspect Electron/Chromium SingletonLock symlink target (<host>-<pid>) strictly via readlink
        if let target = Self.readSymlinkTarget(at: singletonLockURL),
           let lockPID = Self.parseSingletonLockPID(from: target),
           isPIDAlive(lockPID)
        {
            if let validManagedPID, lockPID == validManagedPID {
                sawManagedRunning = true
            } else {
                return .externalConflict(
                    OriginalAppConflictDetail(
                        pid: lockPID,
                        source: .singletonLock,
                        lockTarget: target
                    )
                )
            }
        }

        if let validManagedPID, (sawManagedRunning || isPIDAlive(validManagedPID)) {
            return .managedInstanceRunning(pid: validManagedPID)
        }

        return .clear
    }

    // MARK: - Private Read-Only Helpers

    private static func matchesTargetApp(
        snapshot: RunningAppSnapshot,
        normalizedSourcePath: String?,
        normalizedExecutablePath: String?,
        effectiveBundleID: String?
    ) -> Bool {
        if let effectiveBundleID,
           let appBundleID = snapshot.bundleIdentifier,
           appBundleID == effectiveBundleID {
            return true
        }
        if let normalizedSourcePath,
           let appBundleURL = snapshot.bundleURL,
           normalizedComparisonPath(appBundleURL) == normalizedSourcePath {
            return true
        }
        if let normalizedExecutablePath,
           let appExecutableURL = snapshot.executableURL,
           normalizedComparisonPath(appExecutableURL) == normalizedExecutablePath {
            return true
        }
        if normalizedSourcePath == nil && effectiveBundleID == nil {
            if snapshot.bundleURL?.lastPathComponent == "Antigravity.app" {
                return true
            }
        }
        return false
    }

    private static func normalizedComparisonPath(_ url: URL) -> String {
        let standardized = url.standardizedFileURL.path
        if standardized.hasPrefix("/private/var/") || standardized.hasPrefix("/private/tmp/") {
            return String(standardized.dropFirst("/private".count))
        }
        return standardized
    }

    private static func readSymlinkTarget(at url: URL) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = Darwin.readlink(url.path, &buffer, buffer.count - 1)
        guard length > 0 else {
            return nil
        }
        let bytes = buffer.prefix(length).map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
    }
}

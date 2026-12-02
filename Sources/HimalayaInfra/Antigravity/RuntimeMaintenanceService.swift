public import Foundation
public import HimalayaCore
import AppKit
import Darwin
import os

public struct RuntimeProcessHandle: Sendable, Equatable, Hashable, Identifiable {
    public var id: Int32 { pid }
    public let pid: Int32
    public let bundlePath: String
    public let localizedName: String?
    public let executablePath: String
    public let startTimeSec: UInt64
    public let startTimeUSec: UInt64

    public init(
        pid: Int32,
        bundlePath: String,
        localizedName: String? = nil,
        executablePath: String = "",
        startTimeSec: UInt64 = 0,
        startTimeUSec: UInt64 = 0
    ) {
        self.pid = pid
        self.bundlePath = bundlePath
        self.localizedName = localizedName
        self.executablePath = executablePath
        self.startTimeSec = startTimeSec
        self.startTimeUSec = startTimeUSec
    }
}

/// Process inspection and termination abstraction strictly scoped to isolated runtime bundles.
/// Tests inject an isolated mock controller so host processes are NEVER touched.
public protocol RuntimeProcessController: Sendable {
    func runningIsolatedProcesses(
        for runtimeAppURL: URL,
        protectedSourcePaths: [String]
    ) async -> [RuntimeProcessHandle]
    func terminateGracefully(handle: RuntimeProcessHandle) async -> Bool
    func forceKill(handle: RuntimeProcessHandle) async -> Bool
    func isProcessAlive(handle: RuntimeProcessHandle) async -> Bool
}

public struct WorkspaceRuntimeProcessController: RuntimeProcessController {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "WorkspaceRuntimeProcessController")

    public init() {}

    public func runningIsolatedProcesses(
        for runtimeAppURL: URL,
        protectedSourcePaths: [String]
    ) async -> [RuntimeProcessHandle] {
        let stdTargetPath = runtimeAppURL.standardizedFileURL.path
        let resolvedTargetPath = runtimeAppURL.resolvingSymlinksInPath().standardizedFileURL.path
        let targetPrefixesLower: Set<String> = Set([
            Self.ensureTrailingSlash(stdTargetPath.lowercased()),
            Self.ensureTrailingSlash(resolvedTargetPath.lowercased())
        ])

        var protectedLower: Set<String> = []
        for raw in protectedSourcePaths where !raw.isEmpty {
            let url = URL(fileURLWithPath: raw)
            protectedLower.insert(url.standardizedFileURL.path.lowercased())
            protectedLower.insert(url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased())
        }

        let selfPID = getpid()
        let selfBundleLower = Bundle.main.bundleURL.standardizedFileURL.path.lowercased()
        let selfResolvedLower = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()

        // 1. Collect localized names from NSWorkspace on MainActor
        let workspaceNames: [Int32: String] = await MainActor.run {
            var map: [Int32: String] = [:]
            for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
                if let name = app.localizedName {
                    map[app.processIdentifier] = name
                }
            }
            return map
        }

        // 2. Enumerate full Darwin process table via libproc to catch main app + Electron Helpers/Renderers/GPU + GateLauncher
        var handlesByPID: [Int32: RuntimeProcessHandle] = [:]
        for pid in Self.listAllPIDs() {
            guard pid > 0, pid != selfPID else { continue }
            guard let execPath = Self.executablePath(for: pid), !execPath.isEmpty else { continue }

            let lowerExec = execPath.lowercased()
            // Hard safety red lines (case-insensitive for APFS): NEVER match self, /Applications, ~/Applications, or protected sources
            if Self.isForbiddenProcessPath(
                lowerExec,
                selfBundleLower: selfBundleLower,
                selfResolvedLower: selfResolvedLower,
                protectedLower: protectedLower
            ) {
                continue
            }

            let matchesTarget = targetPrefixesLower.contains { prefix in
                lowerExec.hasPrefix(prefix + "contents/") || lowerExec == prefix.dropLast()
            }
            guard matchesTarget else { continue }

            guard let startStamp = Self.processStartTime(for: pid) else { continue }
            let name = workspaceNames[pid] ?? (execPath as NSString).lastPathComponent
            handlesByPID[pid] = RuntimeProcessHandle(
                pid: pid,
                bundlePath: stdTargetPath,
                localizedName: name,
                executablePath: execPath,
                startTimeSec: startStamp.sec,
                startTimeUSec: startStamp.usec
            )
        }

        return handlesByPID.values.sorted { $0.pid < $1.pid }
    }

    public func terminateGracefully(handle: RuntimeProcessHandle) async -> Bool {
        guard handle.pid > 0, handle.pid != getpid() else { return false }
        // Verify process identity (start time + executable path) before signaling to prevent PID-reuse TOCTOU
        guard Self.verifyHandleIdentity(handle) else { return true }

        let wsHandled = await MainActor.run { () -> Bool in
            guard let app = NSRunningApplication(processIdentifier: handle.pid),
                  !app.isTerminated
            else {
                return false
            }
            return app.terminate()
        }
        if wsHandled {
            return true
        }
        guard Self.verifyHandleIdentity(handle) else { return true }
        return kill(handle.pid, SIGTERM) == 0 || errno == ESRCH
    }

    public func forceKill(handle: RuntimeProcessHandle) async -> Bool {
        guard handle.pid > 0, handle.pid != getpid() else { return false }
        // Re-verify process start timestamp + executable path right before SIGKILL (anti-TOCTOU)
        guard Self.verifyHandleIdentity(handle) else { return true }

        _ = await MainActor.run {
            if let app = NSRunningApplication(processIdentifier: handle.pid), !app.isTerminated {
                _ = app.forceTerminate()
            }
        }
        guard Self.verifyHandleIdentity(handle) else { return true }
        if kill(handle.pid, SIGKILL) == 0 || errno == ESRCH {
            return true
        }
        Self.logger.warning("SIGKILL failed for isolated pid=\(handle.pid) errno=\(errno)")
        return false
    }

    public func isProcessAlive(handle: RuntimeProcessHandle) async -> Bool {
        guard handle.pid > 0 else { return false }
        // If PID no longer matches our original process fingerprint (start time + path), the isolated process has exited.
        guard Self.verifyHandleIdentity(handle) else { return false }
        return kill(handle.pid, 0) == 0
    }

    // MARK: - Darwin libproc Identity Verification

    private static func verifyHandleIdentity(_ handle: RuntimeProcessHandle) -> Bool {
        guard let currentStart = processStartTime(for: handle.pid) else {
            return false
        }
        if handle.startTimeSec != 0 || handle.startTimeUSec != 0 {
            guard currentStart.sec == handle.startTimeSec && currentStart.usec == handle.startTimeUSec else {
                return false
            }
        }
        guard let currentExec = executablePath(for: handle.pid) else {
            return false
        }
        let lowerCurrent = currentExec.lowercased()
        let expectedBundlePrefix = ensureTrailingSlash(handle.bundlePath.lowercased())
        let expectedResolvedPrefix = ensureTrailingSlash(
            URL(fileURLWithPath: handle.bundlePath).resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        )
        if !handle.executablePath.isEmpty {
            return lowerCurrent == handle.executablePath.lowercased()
        }
        return lowerCurrent.hasPrefix(expectedBundlePrefix + "contents/")
            || lowerCurrent.hasPrefix(expectedResolvedPrefix + "contents/")
    }

    private static func listAllPIDs() -> [Int32] {
        let estimatedBytes = proc_listallpids(nil, 0)
        guard estimatedBytes > 0 else { return [] }
        let capacity = Int(estimatedBytes) / MemoryLayout<pid_t>.stride + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualBytes = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_listallpids(base, Int32(buf.count * MemoryLayout<pid_t>.stride))
        }
        guard actualBytes > 0 else { return [] }
        let count = min(pids.count, Int(actualBytes) / MemoryLayout<pid_t>.stride)
        return Array(pids.prefix(count))
    }

    private static func executablePath(for pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = buffer.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_pidpath(pid, base, UInt32(buf.count))
        }
        guard len > 0 else { return nil }
        let bytes = buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func processStartTime(for pid: Int32) -> (sec: UInt64, usec: UInt64)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let res = withUnsafeMutablePointer(to: &info) { ptr in
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, ptr, size)
        }
        guard res == size else { return nil }
        return (info.pbi_start_tvsec, info.pbi_start_tvusec)
    }

    private static func isForbiddenProcessPath(
        _ lowerExec: String,
        selfBundleLower: String,
        selfResolvedLower: String,
        protectedLower: Set<String>
    ) -> Bool {
        if lowerExec.hasPrefix("/applications/")
            || lowerExec.contains("/applications/antigravity.app")
            || lowerExec.hasPrefix("/system/")
            || lowerExec.hasPrefix("/usr/")
            || lowerExec.hasPrefix(ensureTrailingSlash(selfBundleLower))
            || lowerExec.hasPrefix(ensureTrailingSlash(selfResolvedLower)) {
            return true
        }
        for protected in protectedLower {
            if lowerExec == protected || lowerExec.hasPrefix(ensureTrailingSlash(protected)) {
                return true
            }
        }
        return false
    }

    private static func ensureTrailingSlash(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }
}

public struct RuntimeArtifactItem: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { "\(kind.rawValue)::\(path)" }
    public let kind: RuntimeCleanupTargetKind
    public let path: String
    public let exists: Bool
    public let sizeBytes: UInt64

    public init(
        kind: RuntimeCleanupTargetKind,
        path: String,
        exists: Bool,
        sizeBytes: UInt64
    ) {
        self.kind = kind
        self.path = path
        self.exists = exists
        self.sizeBytes = sizeBytes
    }
}

public struct RuntimeMaintenanceInventory: Sendable, Equatable {
    public let runtimeAppItem: RuntimeArtifactItem
    public let stagingItems: [RuntimeArtifactItem]
    public let stateFileItems: [RuntimeArtifactItem]
    public let runningProcesses: [RuntimeProcessHandle]
    public let manifest: RuntimeManifest?

    public init(
        runtimeAppItem: RuntimeArtifactItem,
        stagingItems: [RuntimeArtifactItem],
        stateFileItems: [RuntimeArtifactItem],
        runningProcesses: [RuntimeProcessHandle],
        manifest: RuntimeManifest?
    ) {
        self.runtimeAppItem = runtimeAppItem
        self.stagingItems = stagingItems
        self.stateFileItems = stateFileItems
        self.runningProcesses = runningProcesses
        self.manifest = manifest
    }

    public var runtimeGroupSizeBytes: UInt64 {
        let stagingTotal = stagingItems.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
        return runtimeAppItem.sizeBytes &+ stagingTotal
    }

    public var stateGroupSizeBytes: UInt64 {
        stateFileItems.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
    }

    public var existingStateFileCount: Int {
        stateFileItems.filter(\.exists).count
    }

    public var runtimeGroupExists: Bool {
        runtimeAppItem.exists || !stagingItems.isEmpty
    }

    public var stateGroupExists: Bool {
        existingStateFileCount > 0
    }

    public var hasAnyRemovableArtifacts: Bool {
        runtimeGroupExists || stateGroupExists || !runningProcesses.isEmpty
    }

    public func totalSizeBytes(for selection: RuntimeUninstallSelection) -> UInt64 {
        var total: UInt64 = 0
        if selection.removeRuntimeBundleAndStaging {
            total &+= runtimeGroupSizeBytes
        }
        if selection.removeRuntimeStateFiles {
            total &+= stateGroupSizeBytes
        }
        return total
    }

    public func hasRemovableItems(for selection: RuntimeUninstallSelection) -> Bool {
        if selection.removeRuntimeBundleAndStaging && (runtimeGroupExists || !runningProcesses.isEmpty) {
            return true
        }
        if selection.removeRuntimeStateFiles && stateGroupExists {
            return true
        }
        return false
    }
}

public struct RuntimeUninstallReport: Sendable, Equatable {
    public let mode: RuntimeUninstallMode
    public let terminatedPIDs: [Int32]
    public let forceKilledPIDs: [Int32]
    public let removedPaths: [String]
    public let skippedPaths: [String]
    public let failedItems: [String]
    public let freedBytes: UInt64
    public let isCleanAfterwards: Bool

    public init(
        mode: RuntimeUninstallMode,
        terminatedPIDs: [Int32],
        forceKilledPIDs: [Int32],
        removedPaths: [String],
        skippedPaths: [String],
        failedItems: [String],
        freedBytes: UInt64,
        isCleanAfterwards: Bool
    ) {
        self.mode = mode
        self.terminatedPIDs = terminatedPIDs
        self.forceKilledPIDs = forceKilledPIDs
        self.removedPaths = removedPaths
        self.skippedPaths = skippedPaths
        self.failedItems = failedItems
        self.freedBytes = freedBytes
        self.isCleanAfterwards = isCleanAfterwards
    }
}

public enum RuntimeMaintenanceError: Error, Sendable, Equatable, LocalizedError {
    case pathGuardRejected(String, RuntimeCleanupRejectionReason)
    case symlinkEscapeDetected(String)
    case processesStillRunning([Int32])
    case removalFailed(String, String)
    case verificationFailed([String])

    public var errorDescription: String? {
        switch self {
        case .pathGuardRejected(let path, let reason):
            return "Blocked unsafe cleanup path (\(reason.rawValue)): \(path)"
        case .symlinkEscapeDetected(let path):
            return "Blocked symlink target during cleanup: \(path)"
        case .processesStillRunning(let pids):
            let pidList = pids.map(String.init).joined(separator: ", ")
            return "Isolated Antigravity process(es) did not exit gracefully (PID \(pidList)). Use Force Uninstall to terminate and remove."
        case .removalFailed(let path, let detail):
            return "Failed removing \(path): \(detail)"
        case .verificationFailed(let paths):
            return "Cleanup verification found remaining item(s): \(paths.joined(separator: ", "))"
        }
    }
}

/// Manages inventory scanning, safe termination of isolated runtime process trees,
/// Clean Build pre-purge, interactive uninstall, and one-click Force Uninstall.
/// Strictly confined to Himalaya's own `AppSupportPaths` allowlist via `RuntimeCleanupPathGuard`
/// and non-symlinked parent directory verification.
public struct RuntimeMaintenanceService: Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "RuntimeMaintenanceService")

    public let paths: AppSupportPaths
    public let processController: any RuntimeProcessController
    public let gracefulTimeoutMs: Int
    public let forceGracefulTimeoutMs: Int
    public let forceKillTimeoutMs: Int

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        processController: any RuntimeProcessController = WorkspaceRuntimeProcessController(),
        gracefulTimeoutMs: Int = 2500,
        forceGracefulTimeoutMs: Int = 900,
        forceKillTimeoutMs: Int = 1500
    ) {
        self.paths = paths
        self.processController = processController
        self.gracefulTimeoutMs = gracefulTimeoutMs
        self.forceGracefulTimeoutMs = forceGracefulTimeoutMs
        self.forceKillTimeoutMs = forceKillTimeoutMs
    }

    public func scanInventory(
        appName: String = "Antigravity.app",
        protectedSourcePaths: [String] = [],
        measureSizes: Bool = true
    ) async -> RuntimeMaintenanceInventory {
        let runtimeURL = paths.runtimeAppURL(appName: appName).standardizedFileURL
        let runningProcesses = await processController.runningIsolatedProcesses(
            for: runtimeURL,
            protectedSourcePaths: protectedSourcePaths
        )

        // If any managed parent directory is a symlink, never traverse into it for sizing or staging enumeration.
        let parentDirsSafe = Self.areManagedParentDirectoriesNonSymlink(paths: paths)
        let runtimeExists = parentDirsSafe && Self.pathExistsLstat(runtimeURL.path)
        let runtimeSize = (runtimeExists && measureSizes) ? Self.computeItemSizeBytes(at: runtimeURL) : 0
        let runtimeItem = RuntimeArtifactItem(
            kind: .runtimeBundle,
            path: runtimeURL.path,
            exists: runtimeExists,
            sizeBytes: runtimeSize
        )

        let stagingItems = parentDirsSafe
            ? Self.scanStagingDirectories(in: paths.runtimeDirectoryURL, measureSizes: measureSizes)
            : []

        let stateSpecs: [(RuntimeCleanupTargetKind, URL)] = [
            (.proxyEnv, paths.proxyEnvURL),
            (.telemetryToken, paths.telemetryTokenURL),
            (.telemetrySocket, paths.interposeTelemetrySocketURL),
            (.gateLastError, paths.logsDirectoryURL.appendingPathComponent("gate-last-error.json", isDirectory: false))
        ]
        let stateFileItems = stateSpecs.map { kind, url in
            let stdPath = url.standardizedFileURL.path
            let parentSafe = Self.isNonSymlinkOrAbsent(url.deletingLastPathComponent().standardizedFileURL)
            let exists = parentSafe && Self.pathExistsLstat(stdPath)
            let size = (exists && measureSizes) ? Self.computeItemSizeBytes(at: url) : 0
            return RuntimeArtifactItem(kind: kind, path: stdPath, exists: exists, sizeBytes: size)
        }

        let manifestURL = runtimeURL
            .appendingPathComponent("Contents/Resources", isDirectory: true)
            .appendingPathComponent(RuntimeBuilder.runtimeManifestFileName, isDirectory: false)
        let manifest = (parentDirsSafe && !Self.isSymlink(atPath: runtimeURL.path))
            ? (try? AtomicFileStore.readJSON(RuntimeManifest.self, from: manifestURL))
            : nil

        return RuntimeMaintenanceInventory(
            runtimeAppItem: runtimeItem,
            stagingItems: stagingItems,
            stateFileItems: stateFileItems,
            runningProcesses: runningProcesses,
            manifest: manifest
        )
    }

    public func stopIsolatedProcesses(
        appName: String = "Antigravity.app",
        mode: RuntimeUninstallMode,
        protectedSourcePaths: [String] = []
    ) async throws -> (terminated: [Int32], forceKilled: [Int32]) {
        let runtimeURL = paths.runtimeAppURL(appName: appName).standardizedFileURL
        let handles = await processController.runningIsolatedProcesses(
            for: runtimeURL,
            protectedSourcePaths: protectedSourcePaths
        )
        guard !handles.isEmpty else {
            return ([], [])
        }

        var terminated: [Int32] = []
        var forceKilled: [Int32] = []

        for handle in handles {
            _ = await processController.terminateGracefully(handle: handle)
        }

        let firstWaitMs = (mode == .force) ? forceGracefulTimeoutMs : gracefulTimeoutMs
        let remaining = await waitForExit(handles: handles, timeoutMs: firstWaitMs)

        let exitedGracefully = Set(handles.map(\.pid)).subtracting(Set(remaining.map(\.pid)))
        terminated.append(contentsOf: exitedGracefully.sorted())

        if !remaining.isEmpty {
            switch mode {
            case .standard:
                let remainingPIDs = remaining.map(\.pid).sorted()
                AppLogCenter.shared.warning(
                    category: .runtime,
                    source: "RuntimeMaintenanceService",
                    "Isolated process(es) did not terminate gracefully within \(firstWaitMs)ms: \(remainingPIDs)"
                )
                throw RuntimeMaintenanceError.processesStillRunning(remainingPIDs)

            case .force:
                for handle in remaining {
                    _ = await processController.forceKill(handle: handle)
                }
                let stubborn = await waitForExit(handles: remaining, timeoutMs: forceKillTimeoutMs)
                let killedSet = Set(remaining.map(\.pid)).subtracting(Set(stubborn.map(\.pid)))
                forceKilled.append(contentsOf: killedSet.sorted())
                if !stubborn.isEmpty {
                    let stubbornPIDs = stubborn.map(\.pid).sorted()
                    AppLogCenter.shared.error(
                        category: .runtime,
                        source: "RuntimeMaintenanceService",
                        "Isolated process(es) survived SIGKILL: \(stubbornPIDs)"
                    )
                    throw RuntimeMaintenanceError.processesStillRunning(stubbornPIDs)
                }
            }
        }

        return (terminated, forceKilled)
    }

    /// Pre-purge used by Clean Build: gracefully stops running isolated copies and removes the existing
    /// runtime bundle, stale `.staging-*` directories, and transient runtime state files (`proxy.env`,
    /// `telemetry.token`, telemetry socket, `gate-last-error.json`).
    public func purgeForCleanBuild(
        appName: String = "Antigravity.app",
        protectedSourcePaths: [String] = []
    ) async throws -> RuntimeUninstallReport {
        try await executeUninstall(
            appName: appName,
            mode: .standard,
            selection: .forceAll,
            protectedSourcePaths: protectedSourcePaths,
            measureFreedBytes: false
        )
    }

    public func executeUninstall(
        appName: String = "Antigravity.app",
        mode: RuntimeUninstallMode,
        selection: RuntimeUninstallSelection,
        protectedSourcePaths: [String] = [],
        measureFreedBytes: Bool = true,
        onStage: (@Sendable (RuntimeUninstallStage) -> Void)? = nil
    ) async throws -> RuntimeUninstallReport {
        guard RuntimeCleanupPathGuard.isValidRuntimeAppName(appName) else {
            throw RuntimeMaintenanceError.pathGuardRejected(appName, .unexpectedFileName)
        }

        // Critical C3 defense: verify none of our managed parent directories is a symlink BEFORE scanning or deleting.
        try validateManagedParentDirectories()

        let effectiveSelection = (mode == .force) ? .forceAll : selection
        let runtimeURL = paths.runtimeAppURL(appName: appName).standardizedFileURL
        let inventory = await scanInventory(
            appName: appName,
            protectedSourcePaths: protectedSourcePaths,
            measureSizes: measureFreedBytes
        )

        var removedPaths: [String] = []
        var skippedPaths: [String] = []
        var failedItems: [String] = []
        var freedBytes: UInt64 = 0

        // Stage 1: Terminate running isolated runtime process tree
        onStage?(.terminatingProcesses)
        let stopResult: (terminated: [Int32], forceKilled: [Int32])
        if effectiveSelection.removeRuntimeBundleAndStaging || mode == .force {
            stopResult = try await stopIsolatedProcesses(
                appName: appName,
                mode: mode,
                protectedSourcePaths: protectedSourcePaths
            )
        } else {
            stopResult = ([], [])
        }

        // Stage 2: Remove runtime bundle + stale staging directories
        onStage?(.removingRuntimeBundle)
        if effectiveSelection.removeRuntimeBundleAndStaging {
            if mode == .force {
                // Ensure parent runtime directory itself is writable before force deletion
                Self.relaxDirectoryPermissionFD(atPath: paths.runtimeDirectoryURL.path)
            }
            let bundleTargets = [inventory.runtimeAppItem] + inventory.stagingItems
            for item in bundleTargets {
                try removeArtifactItem(
                    item,
                    expectedRuntimeAppPath: runtimeURL.path,
                    protectedSourcePaths: protectedSourcePaths,
                    force: mode == .force,
                    removedPaths: &removedPaths,
                    skippedPaths: &skippedPaths,
                    failedItems: &failedItems,
                    freedBytes: &freedBytes
                )
            }
        }

        // Stage 3: Remove transient runtime state files
        onStage?(.removingRuntimeState)
        if effectiveSelection.removeRuntimeStateFiles {
            for item in inventory.stateFileItems {
                try removeArtifactItem(
                    item,
                    expectedRuntimeAppPath: runtimeURL.path,
                    protectedSourcePaths: protectedSourcePaths,
                    force: mode == .force,
                    removedPaths: &removedPaths,
                    skippedPaths: &skippedPaths,
                    failedItems: &failedItems,
                    freedBytes: &freedBytes
                )
            }
        }

        // Stage 4: Verify clean state
        onStage?(.verifyingClean)
        var remainingPaths: [String] = []
        if effectiveSelection.removeRuntimeBundleAndStaging {
            if Self.pathExistsLstat(runtimeURL.path) {
                remainingPaths.append(runtimeURL.path)
            }
            for stale in Self.scanStagingDirectories(in: paths.runtimeDirectoryURL, measureSizes: false) where stale.exists {
                remainingPaths.append(stale.path)
            }
        }
        if effectiveSelection.removeRuntimeStateFiles {
            for item in inventory.stateFileItems where Self.pathExistsLstat(item.path) {
                remainingPaths.append(item.path)
            }
        }

        if !remainingPaths.isEmpty {
            let err = RuntimeMaintenanceError.verificationFailed(remainingPaths)
            AppLogCenter.shared.error(
                category: .runtime,
                source: "RuntimeMaintenanceService",
                "Uninstall verification failed (mode=\(mode.rawValue)): \(err.localizedDescription)"
            )
            throw err
        }

        if !failedItems.isEmpty && mode == .standard {
            throw RuntimeMaintenanceError.removalFailed(
                failedItems.first ?? runtimeURL.path,
                failedItems.joined(separator: "; ")
            )
        }

        AppLogCenter.shared.info(
            category: .runtime,
            source: "RuntimeMaintenanceService",
            "Completed runtime uninstall (mode=\(mode.rawValue), removed=\(removedPaths.count), terminated=\(stopResult.terminated.count), forceKilled=\(stopResult.forceKilled.count), freedBytes=\(freedBytes))"
        )

        return RuntimeUninstallReport(
            mode: mode,
            terminatedPIDs: stopResult.terminated,
            forceKilledPIDs: stopResult.forceKilled,
            removedPaths: removedPaths,
            skippedPaths: skippedPaths,
            failedItems: failedItems,
            freedBytes: freedBytes,
            isCleanAfterwards: remainingPaths.isEmpty
        )
    }

    // MARK: - Parent Directory Anti-Symlink & Safe Removal Helpers

    private func validateManagedParentDirectories() throws {
        let managedParents = [
            paths.rootURL,
            paths.runtimeDirectoryURL,
            paths.logsDirectoryURL,
            paths.interposeTelemetrySocketURL.deletingLastPathComponent()
        ]
        for dir in managedParents {
            let std = dir.standardizedFileURL
            if Self.isSymlink(atPath: std.path) {
                Self.logger.fault("Blocked cleanup because managed parent directory is a symlink: \(std.path, privacy: .public)")
                throw RuntimeMaintenanceError.symlinkEscapeDetected(std.path)
            }
        }
    }

    private static func areManagedParentDirectoriesNonSymlink(paths: AppSupportPaths) -> Bool {
        let managedParents = [
            paths.rootURL,
            paths.runtimeDirectoryURL,
            paths.logsDirectoryURL
        ]
        return managedParents.allSatisfy { isNonSymlinkOrAbsent($0.standardizedFileURL) }
    }

    private static func isNonSymlinkOrAbsent(_ url: URL) -> Bool {
        !isSymlink(atPath: url.path)
    }

    private static func isSymlink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private func removeArtifactItem(
        _ item: RuntimeArtifactItem,
        expectedRuntimeAppPath: String,
        protectedSourcePaths: [String],
        force: Bool,
        removedPaths: inout [String],
        skippedPaths: inout [String],
        failedItems: inout [String],
        freedBytes: inout UInt64
    ) throws {
        let allowedRoot = paths.rootURL.standardizedFileURL.path
        let allowedSocket = paths.interposeTelemetrySocketURL.standardizedFileURL.path

        // 1. Validate lexical path
        let verdict = RuntimeCleanupPathGuard.validate(
            candidatePath: item.path,
            kind: item.kind,
            allowedRootPath: allowedRoot,
            expectedRuntimeAppPath: expectedRuntimeAppPath,
            allowedSocketPath: allowedSocket,
            protectedSourcePaths: protectedSourcePaths
        )
        guard verdict.isAllowed else {
            if case .rejected(let reason) = verdict {
                Self.logger.fault("RuntimeCleanupPathGuard rejected \(item.path, privacy: .public) reason=\(reason.rawValue, privacy: .public)")
                throw RuntimeMaintenanceError.pathGuardRejected(item.path, reason)
            }
            return
        }

        // 2. Re-verify parent directory is NOT a symlink and resolves to the canonical expected parent
        let itemURL = URL(fileURLWithPath: item.path).standardizedFileURL
        let parentURL = itemURL.deletingLastPathComponent().standardizedFileURL
        if Self.isSymlink(atPath: parentURL.path) {
            throw RuntimeMaintenanceError.symlinkEscapeDetected(parentURL.path)
        }
        let resolvedParentPath = parentURL.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedRootPath = paths.rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedCandidate = (resolvedParentPath as NSString).appendingPathComponent(itemURL.lastPathComponent)
        let resolvedExpectedRuntime = URL(fileURLWithPath: expectedRuntimeAppPath)
            .deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .appendingPathComponent(URL(fileURLWithPath: expectedRuntimeAppPath).lastPathComponent)
            .standardizedFileURL.path
        let resolvedSocket = paths.interposeTelemetrySocketURL
            .deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .appendingPathComponent(paths.interposeTelemetrySocketURL.lastPathComponent)
            .standardizedFileURL.path

        let resolvedVerdict = RuntimeCleanupPathGuard.validate(
            candidatePath: resolvedCandidate,
            kind: item.kind,
            allowedRootPath: resolvedRootPath,
            expectedRuntimeAppPath: resolvedExpectedRuntime,
            allowedSocketPath: resolvedSocket,
            protectedSourcePaths: protectedSourcePaths
        )
        guard resolvedVerdict.isAllowed else {
            if case .rejected(let reason) = resolvedVerdict {
                Self.logger.fault("Resolved parent path guard rejected \(resolvedCandidate, privacy: .public) reason=\(reason.rawValue, privacy: .public)")
                throw RuntimeMaintenanceError.pathGuardRejected(resolvedCandidate, reason)
            }
            return
        }

        var st = stat()
        guard lstat(item.path, &st) == 0 else {
            skippedPaths.append(item.path)
            return
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            if force {
                // Force mode unlinks the symlink itself without EVER traversing its target.
                if unlink(item.path) == 0 || errno == ENOENT {
                    removedPaths.append(item.path)
                } else {
                    failedItems.append("\(item.path): unlink errno \(errno)")
                }
                return
            } else {
                throw RuntimeMaintenanceError.symlinkEscapeDetected(item.path)
            }
        }

        if fileType == S_IFSOCK {
            if unlink(item.path) == 0 || errno == ENOENT {
                removedPaths.append(item.path)
            } else {
                let errText = String(cString: strerror(errno))
                if force {
                    failedItems.append("\(item.path): \(errText)")
                } else {
                    throw RuntimeMaintenanceError.removalFailed(item.path, errText)
                }
            }
            return
        }

        let fm = FileManager.default
        do {
            try fm.removeItem(atPath: item.path)
            removedPaths.append(item.path)
            freedBytes &+= item.sizeBytes
        } catch {
            if force {
                Self.relaxPermissionsFDTree(atPath: item.path)
                do {
                    if Self.pathExistsLstat(item.path) {
                        try fm.removeItem(atPath: item.path)
                    }
                    removedPaths.append(item.path)
                    freedBytes &+= item.sizeBytes
                } catch {
                    Self.logger.error("Force removal failed for \(item.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    failedItems.append("\(item.path): \(error.localizedDescription)")
                }
            } else {
                throw RuntimeMaintenanceError.removalFailed(item.path, error.localizedDescription)
            }
        }
    }

    private func waitForExit(handles: [RuntimeProcessHandle], timeoutMs: Int) async -> [RuntimeProcessHandle] {
        let pollIntervalMs = 50
        let maxIterations = max(1, timeoutMs / pollIntervalMs)
        var alive = handles

        for _ in 0..<maxIterations {
            var nextAlive: [RuntimeProcessHandle] = []
            for handle in alive {
                if await processController.isProcessAlive(handle: handle) {
                    nextAlive.append(handle)
                }
            }
            alive = nextAlive
            if alive.isEmpty {
                return []
            }
            do {
                try await Task.sleep(for: .milliseconds(pollIntervalMs))
            } catch {
                break
            }
        }
        return alive
    }

    private static func scanStagingDirectories(
        in runtimeDirectoryURL: URL,
        measureSizes: Bool
    ) -> [RuntimeArtifactItem] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: runtimeDirectoryURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return []
        }
        return entries
            .filter { $0.lastPathComponent.lowercased().hasPrefix(".staging-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                let stdPath = url.standardizedFileURL.path
                let exists = pathExistsLstat(stdPath)
                let size = (exists && measureSizes) ? computeItemSizeBytes(at: url) : 0
                return RuntimeArtifactItem(kind: .stagingDirectory, path: stdPath, exists: exists, sizeBytes: size)
            }
    }

    private static func pathExistsLstat(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// Computes on-disk byte size without following symbolic links.
    public static func computeItemSizeBytes(at url: URL) -> UInt64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return 0 }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK || fileType == S_IFSOCK {
            return 0
        }
        if fileType == S_IFREG {
            return UInt64(max(0, st.st_size))
        }
        guard fileType == S_IFDIR else { return 0 }

        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }

        var total: UInt64 = 0
        for case let childURL as URL in enumerator {
            guard let values = try? childURL.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]
            ) else {
                continue
            }
            if values.isSymbolicLink == true {
                continue
            }
            if values.isRegularFile == true {
                let bytes = values.totalFileAllocatedSize ?? values.fileSize ?? 0
                total &+= UInt64(max(0, bytes))
            }
        }
        return total
    }

    /// TOCTOU-free FD-based permission & immutable-flag unlock for a single directory.
    private static func relaxDirectoryPermissionFD(atPath path: String) {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { _ = close(fd) }
        _ = fchflags(fd, 0)
        _ = fchmod(fd, 0o700)
    }

    /// TOCTOU-free FD-based recursive permission & `uchg` flag relaxation.
    /// Uses `open`/`openat` with `O_NOFOLLOW`, `fstat`, `fchflags`, and `fchmod` so symlinks can NEVER be followed.
    private static func relaxPermissionsFDTree(atPath path: String) {
        let rootFD = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard rootFD >= 0 else { return }
        relaxFDRecursively(fd: rootFD, depth: 0)
    }

    private static func relaxFDRecursively(fd: Int32, depth: Int) {
        guard depth < 64 else {
            _ = close(fd)
            return
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            _ = close(fd)
            return
        }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            _ = close(fd)
            return
        }
        if fileType == S_IFREG {
            _ = fchflags(fd, 0)
            _ = fchmod(fd, 0o600)
            _ = close(fd)
            return
        }
        guard fileType == S_IFDIR else {
            _ = close(fd)
            return
        }

        _ = fchflags(fd, 0)
        _ = fchmod(fd, 0o700)

        guard let dir = fdopendir(fd) else {
            _ = close(fd)
            return
        }
        defer { _ = closedir(dir) }

        let dirFD = dirfd(dir)
        while let entryPtr = readdir(dir) {
            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
                    String(cString: cstr)
                }
            }
            if name == "." || name == ".." {
                continue
            }
            let childFD = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if childFD >= 0 {
                relaxFDRecursively(fd: childFD, depth: depth + 1)
            }
        }
    }
}

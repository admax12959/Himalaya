import Foundation

/// Execution mode for uninstalling Himalaya-managed Antigravity runtime artifacts.
public enum RuntimeUninstallMode: String, Sendable, Equatable, Hashable, CaseIterable {
    /// Interactive uninstall: graceful process stop + user-selected artifact categories.
    case standard
    /// One-click force uninstall: graceful-then-SIGKILL isolated process stop + forceful purge of all managed runtime artifacts & state.
    case force
}

/// Ordered stages of a runtime uninstall or force-uninstall run.
public enum RuntimeUninstallStage: Int, Sendable, Equatable, Hashable, CaseIterable, Comparable {
    case terminatingProcesses = 0
    case removingRuntimeBundle = 1
    case removingRuntimeState = 2
    case verifyingClean = 3

    public static func < (lhs: RuntimeUninstallStage, rhs: RuntimeUninstallStage) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var next: RuntimeUninstallStage? {
        RuntimeUninstallStage(rawValue: rawValue + 1)
    }
}

/// User-confirmed selection of which Himalaya-managed artifact groups to delete.
public struct RuntimeUninstallSelection: Sendable, Equatable, Hashable {
    public var removeRuntimeBundleAndStaging: Bool
    public var removeRuntimeStateFiles: Bool

    public init(
        removeRuntimeBundleAndStaging: Bool = true,
        removeRuntimeStateFiles: Bool = false
    ) {
        self.removeRuntimeBundleAndStaging = removeRuntimeBundleAndStaging
        self.removeRuntimeStateFiles = removeRuntimeStateFiles
    }

    public static let standardDefault = RuntimeUninstallSelection(
        removeRuntimeBundleAndStaging: true,
        removeRuntimeStateFiles: false
    )

    public static let forceAll = RuntimeUninstallSelection(
        removeRuntimeBundleAndStaging: true,
        removeRuntimeStateFiles: true
    )

    public var isEmpty: Bool {
        !removeRuntimeBundleAndStaging && !removeRuntimeStateFiles
    }
}

/// Explicit finite state machine enforcing inventory scanning, mandatory user confirmation,
/// single-flight execution, and strict separation between graceful standard uninstall and force uninstall.
public struct RuntimeUninstallMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case idle
        case scanning(mode: RuntimeUninstallMode)
        case awaitingConfirmation(
            mode: RuntimeUninstallMode,
            hasRunningProcesses: Bool,
            hasRemovableArtifacts: Bool
        )
        case executing(mode: RuntimeUninstallMode, stage: RuntimeUninstallStage)
        case completed(mode: RuntimeUninstallMode)
        case failed(mode: RuntimeUninstallMode)
    }

    public enum Event: Sendable, Equatable, Hashable {
        case requestUninstall(mode: RuntimeUninstallMode)
        case inventoryReady(hasRunningProcesses: Bool, hasRemovableArtifacts: Bool)
        case escalateToForceConfirmation
        case cancel
        case confirm
        case stageSucceeded
        case stageFailed
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case scanInventory(mode: RuntimeUninstallMode)
        case terminateProcessesGracefully
        case forceKillProcesses
        case removeRuntimeBundle(force: Bool)
        case removeRuntimeState(force: Bool)
        case verifyClean
        case notifyRuntimeInvalidated
    }

    public private(set) var state: State

    public init(initialState: State = .idle) {
        self.state = initialState
    }

    public var isExecuting: Bool {
        if case .executing = state { return true }
        return false
    }

    public var isScanning: Bool {
        if case .scanning = state { return true }
        return false
    }

    public var isAwaitingConfirmation: Bool {
        if case .awaitingConfirmation = state { return true }
        return false
    }

    @discardableResult
    public mutating func transition(event: Event) -> [Effect] {
        switch (state, event) {
        case (.idle, .requestUninstall(let mode)),
             (.completed, .requestUninstall(let mode)),
             (.failed, .requestUninstall(let mode)):
            state = .scanning(mode: mode)
            return [.scanInventory(mode: mode)]

        case (.scanning(let mode), .inventoryReady(let hasRunning, let hasRemovable)):
            state = .awaitingConfirmation(
                mode: mode,
                hasRunningProcesses: hasRunning,
                hasRemovableArtifacts: hasRemovable
            )
            return [.none]

        case (.scanning, .cancel),
             (.awaitingConfirmation, .cancel):
            state = .idle
            return [.none]

        case (.awaitingConfirmation(.standard, let hasRunning, let hasRemovable), .escalateToForceConfirmation):
            state = .awaitingConfirmation(
                mode: .force,
                hasRunningProcesses: hasRunning,
                hasRemovableArtifacts: hasRemovable
            )
            return [.none]

        case (.awaitingConfirmation(let mode, _, _), .confirm):
            state = .executing(mode: mode, stage: .terminatingProcesses)
            return [Self.effect(for: .terminatingProcesses, mode: mode)]

        case (.executing(let mode, let stage), .stageSucceeded):
            if let nextStage = stage.next {
                state = .executing(mode: mode, stage: nextStage)
                return [Self.effect(for: nextStage, mode: mode)]
            } else {
                state = .completed(mode: mode)
                return [.notifyRuntimeInvalidated]
            }

        case (.executing(let mode, _), .stageFailed):
            state = .failed(mode: mode)
            return [.none]

        case (.completed, .reset),
             (.failed, .reset),
             (.awaitingConfirmation, .reset),
             (.scanning, .reset):
            state = .idle
            return [.none]

        default:
            return [.none]
        }
    }

    private static func effect(for stage: RuntimeUninstallStage, mode: RuntimeUninstallMode) -> Effect {
        let isForce = (mode == .force)
        switch stage {
        case .terminatingProcesses:
            return isForce ? .forceKillProcesses : .terminateProcessesGracefully
        case .removingRuntimeBundle:
            return .removeRuntimeBundle(force: isForce)
        case .removingRuntimeState:
            return .removeRuntimeState(force: isForce)
        case .verifyingClean:
            return .verifyClean
        }
    }
}

// MARK: - Compile-Time & Runtime Host Safety Boundary Guard

public enum RuntimeCleanupTargetKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case runtimeBundle
    case stagingDirectory
    case proxyEnv
    case telemetryToken
    case telemetrySocket
    case gateLastError
}

public enum RuntimeCleanupRejectionReason: String, Sendable, Equatable, Hashable {
    case emptyOrRelativePath
    case pathTraversalComponent
    case protectedSystemOrHostApp
    case protectedUserAntigravityData
    case protectedHimalayaConfigOrSingBox
    case outsideAllowedScope
    case unexpectedFileName
}

public enum RuntimeCleanupGuardVerdict: Sendable, Equatable, Hashable {
    case allowed
    case rejected(RuntimeCleanupRejectionReason)

    public var isAllowed: Bool {
        self == .allowed
    }
}

/// Pure, side-effect-free allowlist + denylist path boundary validator.
/// Guarantees that neither Clean Build nor Uninstall / Force Uninstall can ever delete
/// host `/Applications/Antigravity.app`, `~/Applications/Antigravity.app`, original user data,
/// global proxy config, `sing-box`, LaunchAgents, or symlink-escaped targets (case-insensitive for APFS).
public enum RuntimeCleanupPathGuard {
    /// Validates that an app bundle name is a safe single-level `.app` name (not empty, no `/`,
    /// not `.` or `..`, not hidden/dot-prefixed such as `.staging-*.app`, and ending with `.app`).
    public static func isValidRuntimeAppName(_ name: String) -> Bool {
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\0"),
              name != ".",
              name != "..",
              !name.hasPrefix("."),
              name.lowercased().hasSuffix(".app"),
              name.count > ".app".count
        else {
            return false
        }
        return true
    }

    public static func validate(
        candidatePath: String,
        kind: RuntimeCleanupTargetKind,
        allowedRootPath: String,
        expectedRuntimeAppPath: String,
        allowedSocketPath: String,
        protectedSourcePaths: [String] = []
    ) -> RuntimeCleanupGuardVerdict {
        guard isSafeAbsoluteRawPath(candidatePath),
              isSafeAbsoluteRawPath(allowedRootPath),
              isSafeAbsoluteRawPath(expectedRuntimeAppPath),
              isSafeAbsoluteRawPath(allowedSocketPath)
        else {
            if candidatePath.split(separator: "/").contains("..")
                || allowedRootPath.split(separator: "/").contains("..")
                || expectedRuntimeAppPath.split(separator: "/").contains("..")
                || allowedSocketPath.split(separator: "/").contains("..") {
                return .rejected(.pathTraversalComponent)
            }
            return .rejected(.emptyOrRelativePath)
        }

        let normalizedCandidate = normalizePath(candidatePath)
        let normalizedRoot = normalizePath(allowedRootPath)
        let normalizedRuntimeApp = normalizePath(expectedRuntimeAppPath)
        let normalizedRuntimeDir = normalizePath((normalizedRoot as NSString).appendingPathComponent("runtime"))
        let normalizedSocket = normalizePath(allowedSocketPath)

        let lowerCandidate = normalizedCandidate.lowercased()
        let lowerRoot = normalizedRoot.lowercased()
        let lowerRuntimeApp = normalizedRuntimeApp.lowercased()
        let lowerRuntimeDir = normalizedRuntimeDir.lowercased()
        let lowerSocket = normalizedSocket.lowercased()

        // 1. Hard denylist (case-insensitive for APFS): never touch host Applications, system dirs, or protected source apps
        if isUnderOrEqual(lowerCandidate, prefix: "/applications")
            || lowerCandidate.contains("/applications/antigravity.app")
            || isUnderOrEqual(lowerCandidate, prefix: "/system")
            || isUnderOrEqual(lowerCandidate, prefix: "/usr")
            || isUnderOrEqual(lowerCandidate, prefix: "/library") {
            return .rejected(.protectedSystemOrHostApp)
        }

        for protectedPath in protectedSourcePaths where !protectedPath.isEmpty {
            let lowerProtected = normalizePath(protectedPath).lowercased()
            if isUnderOrEqual(lowerCandidate, prefix: lowerProtected)
                || isUnderOrEqual(lowerProtected, prefix: lowerCandidate) {
                return .rejected(.protectedSystemOrHostApp)
            }
        }

        // 2. Hard denylist (case-insensitive): never touch original Antigravity user data directory or LaunchAgents
        if lowerCandidate.contains("/library/application support/antigravity")
            || lowerCandidate.contains("/library/launchagents") {
            return .rejected(.protectedUserAntigravityData)
        }

        // 3. Hard denylist (case-insensitive): never touch Himalaya user config, preferences, sing-box, updates, or main log
        let protectedHimalayaRelative = [
            "config.json",
            "preferences.json",
            "sing-box",
            "updates",
            "logs/himalaya.log"
        ]
        for rel in protectedHimalayaRelative {
            let protectedFull = normalizePath((normalizedRoot as NSString).appendingPathComponent(rel)).lowercased()
            if isUnderOrEqual(lowerCandidate, prefix: protectedFull)
                || lowerCandidate == lowerRoot {
                return .rejected(.protectedHimalayaConfigOrSingBox)
            }
        }

        // 4. Exact allowlist per target kind (case-insensitive path matching for APFS consistency)
        switch kind {
        case .runtimeBundle:
            let parent = normalizePath((normalizedCandidate as NSString).deletingLastPathComponent).lowercased()
            let baseName = (normalizedCandidate as NSString).lastPathComponent
            guard parent == lowerRuntimeDir else {
                return .rejected(.outsideAllowedScope)
            }
            guard lowerCandidate == lowerRuntimeApp,
                  isValidRuntimeAppName(baseName)
            else {
                return .rejected(.unexpectedFileName)
            }
            return .allowed

        case .stagingDirectory:
            let parent = normalizePath((normalizedCandidate as NSString).deletingLastPathComponent).lowercased()
            guard parent == lowerRuntimeDir else {
                return .rejected(.outsideAllowedScope)
            }
            let name = (normalizedCandidate as NSString).lastPathComponent
            guard name.lowercased().hasPrefix(".staging-"), name.count > ".staging-".count else {
                return .rejected(.unexpectedFileName)
            }
            return .allowed

        case .proxyEnv:
            let expected = normalizePath((normalizedRoot as NSString).appendingPathComponent("proxy.env")).lowercased()
            return lowerCandidate == expected ? .allowed : .rejected(.outsideAllowedScope)

        case .telemetryToken:
            let expected = normalizePath((normalizedRoot as NSString).appendingPathComponent("telemetry.token")).lowercased()
            return lowerCandidate == expected ? .allowed : .rejected(.outsideAllowedScope)

        case .telemetrySocket:
            guard lowerCandidate == lowerSocket else {
                return .rejected(.outsideAllowedScope)
            }
            let name = (normalizedCandidate as NSString).lastPathComponent.lowercased()
            guard name.hasPrefix("hm-"), name.hasSuffix(".sock") else {
                return .rejected(.unexpectedFileName)
            }
            return .allowed

        case .gateLastError:
            let expected = normalizePath((normalizedRoot as NSString).appendingPathComponent("logs/gate-last-error.json")).lowercased()
            return lowerCandidate == expected ? .allowed : .rejected(.outsideAllowedScope)
        }
    }

    private static func isSafeAbsoluteRawPath(_ path: String) -> Bool {
        guard !path.isEmpty, path.hasPrefix("/"), !path.contains("\0") else {
            return false
        }
        return !path.split(separator: "/").contains("..")
    }

    private static func normalizePath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func isUnderOrEqual(_ path: String, prefix: String) -> Bool {
        if path == prefix { return true }
        let normalizedPrefix = prefix.hasSuffix("/") ? prefix : prefix + "/"
        return path.hasPrefix(normalizedPrefix)
    }
}

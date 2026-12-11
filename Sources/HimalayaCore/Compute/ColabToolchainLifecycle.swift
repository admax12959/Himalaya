public import Foundation

// MARK: - Policy (single source of truth for toolchain constants)

/// The Colab pipeline FSM state as seen by the toolchain mutation gate.
public typealias ColabPipelineState = ColabPipelineMachine.State

public enum ColabToolchainPolicy {
    /// Recommended CLI version Himalaya has verified end-to-end.
    public static let testedCLIVersion = "0.8.1"
    /// All CLI versions verified end-to-end as fully compatible (`0.8.0` remains supported via `proxy_guard`'s `suppress_origin` shim).
    public static let compatibleCLIVersions: [String] = ["0.8.0", "0.8.1"]
    public static let minimumUVVersion = "0.5.0"
    /// A `.running` canvas that has not resolved after this long fails with `.timedOut` (deadlock guard).
    public static let maxWaitingDurationSeconds = 900
    /// `module:symbol` pairs imported by `ColabPythonBridgeScripts`; a missing one must block launches (fail-closed).
    public static let requiredPrivateSymbols: [String] = [
        "colab_cli.client:Client", "colab_cli.client:Client.assign", "colab_cli.client:Client.unassign",
        "colab_cli.client:Client.list_assignments", "colab_cli.client:Prod",
        "colab_cli.client:Accelerator", "colab_cli.client:PostAssignmentResponse", "colab_cli.client:Shape",
        "colab_cli.client:Variant", "colab_cli.client:resolve_assign_shape",
        "colab_cli.state:SessionState", "colab_cli.state:StateStore",
        "colab_cli.common:state",
        "colab_cli.commands.automation:ColabRuntime", "colab_cli.commands.automation:run_automation",
        "colab_cli.commands.automation:show_drive_auth_url",
        "colab_cli.cli:main",
    ]

    public static func isUVVersionSupported(_ version: String?) -> Bool {
        guard let v = ColabToolchainVersion(version), let min = ColabToolchainVersion(minimumUVVersion) else { return false }
        return v >= min
    }
}

/// Numeric `major.minor[.patch]` prefix of a version string; any pre-release/build suffix is ignored.
public struct ColabToolchainVersion: Sendable, Equatable, Hashable, Comparable {
    public let major: Int, minor: Int, patch: Int

    public init?(_ raw: String?) {
        guard let raw, let start = raw.firstIndex(where: \.isASCIIDigit) else { return nil }
        let parts = raw[start...].prefix { $0.isASCIIDigit || $0 == "." }.split(separator: ".", omittingEmptySubsequences: false).prefix(3).map { Int($0) }
        guard parts.count >= 2, let ma = parts[0], let mi = parts[1], parts.count < 3 || parts[2] != nil else { return nil }
        (major, minor, patch) = (ma, mi, parts.count == 3 ? (parts[2] ?? 0) : 0)
    }

    public static func < (l: Self, r: Self) -> Bool { (l.major, l.minor, l.patch) < (r.major, r.minor, r.patch) }
}

private extension Character { var isASCIIDigit: Bool { ("0"..."9").contains(self) } }

// MARK: - Value types

public enum ColabToolchainInstallSource: String, Sendable, Equatable, Hashable, Codable {
    case uvManaged, pipx, externalManaged, customPath, unknown
}

public enum ColabToolchainCompatibility: Sendable, Equatable, Hashable, Codable {
    case notInstalled
    case compatible(version: String)
    /// Same major.minor as the tested version with a newer patch and all private symbols present: allowed with a yellow card.
    case compatibleUnverified(version: String)
    case updateAvailable(installed: String, recommended: String)
    case incompatible(version: String?, missingSymbols: [String])
    case brokenPython
    case missingPySocks

    /// Deterministic classification. Order is fail-closed: structural breakage first, then symbols/version, then PySocks.
    public static func evaluate(hasExecutable: Bool, hasPython: Bool, version: String?, missingSymbols: [String], hasPySocks: Bool, requiresPySocks: Bool) -> Self {
        guard hasExecutable else { return .notInstalled }
        guard hasPython else { return .brokenPython }
        guard let raw = version, let installed = ColabToolchainVersion(raw), let tested = ColabToolchainVersion(ColabToolchainPolicy.testedCLIVersion) else {
            return .incompatible(version: version, missingSymbols: missingSymbols)
        }
        if !missingSymbols.isEmpty || installed.major != tested.major || (installed.major, installed.minor) > (tested.major, tested.minor) {
            return .incompatible(version: raw, missingSymbols: missingSymbols)
        }
        if requiresPySocks && !hasPySocks { return .missingPySocks }
        if installed == tested || ColabToolchainPolicy.compatibleCLIVersions.compactMap(ColabToolchainVersion.init).contains(installed) {
            return .compatible(version: raw)
        }
        // Older unverified version → recommend the tested version; same major.minor with newer patch → yellow-card pass.
        return installed > tested ? .compatibleUnverified(version: raw) : .updateAvailable(installed: raw, recommended: ColabToolchainPolicy.testedCLIVersion)
    }

    /// Launching sessions is allowed (possibly with a warning).
    public var allowsLaunch: Bool {
        switch self {
        case .compatible, .compatibleUnverified, .updateAvailable: true
        case .notInstalled, .incompatible, .brokenPython, .missingPySocks: false
        }
    }

    /// Nothing left to fix: the `.ready` canvas.
    public var isHealthy: Bool {
        switch self {
        case .compatible, .compatibleUnverified: true
        default: false
        }
    }

    public var isIncompatible: Bool { if case .incompatible = self { true } else { false } }

    public var version: String? {
        switch self {
        case .compatible(let v), .compatibleUnverified(let v), .updateAvailable(let v, _): v
        case .incompatible(let v, _): v
        case .notInstalled, .brokenPython, .missingPySocks: nil
        }
    }

    /// The one primary action that resolves this state (nil when nothing to do).
    public var recommendedOperation: ColabToolchainOperationKind? {
        switch self {
        case .notInstalled: .install
        case .updateAvailable(_, let rec): .upgrade(targetVersion: rec)
        case .incompatible: .switchToCompatible(targetVersion: ColabToolchainPolicy.testedCLIVersion)
        case .brokenPython, .missingPySocks: .repair
        case .compatible, .compatibleUnverified: nil
        }
    }
}

/// Pure model behind `NetworkRouteStrip`. Never trusts an empty-truth `.direct` or an unconfirmed port.
public enum ColabToolchainPreflightRoute: Sendable, Equatable, Hashable, Codable {
    case unconfigured
    case checking
    case proxyReady(endpoint: String)
    case proxyUnreachable(endpoint: String)
    case socks5Only(endpoint: String, verified: Bool)
    case directReady
    case directBlocked(mirrorConfirmed: Bool)

    /// Strict fail-closed: only a real, completed HEAD pre-check (or an explicit mirror confirmation) enables the primary button.
    public var canLaunchNetworkMutation: Bool {
        switch self {
        case .proxyReady, .directReady, .socks5Only(_, verified: true), .directBlocked(mirrorConfirmed: true): true
        case .unconfigured, .checking, .proxyUnreachable, .socks5Only(_, verified: false), .directBlocked(mirrorConfirmed: false): false
        }
    }
}

public enum ColabToolchainOperationKind: Sendable, Equatable, Hashable, Codable {
    case install
    case reinstallAfterUninstall
    case upgrade(targetVersion: String)
    case switchToCompatible(targetVersion: String)
    case repair
    case uninstall(purgeAccounts: Bool)

    /// Stable wire name used in `ColabToolchainProgressSnapshot.operation`.
    public var tag: String {
        switch self {
        case .install: "install"
        case .reinstallAfterUninstall: "reinstallAfterUninstall"
        case .upgrade: "upgrade"
        case .switchToCompatible: "switchToCompatible"
        case .repair: "repair"
        case .uninstall(let purge): purge ? "uninstallL2" : "uninstallL1"
        }
    }

    /// install/reinstall: prepare tool → download CLI → verify; upgrade/switch/repair: install target → verify; uninstall: remove → verify.
    public var totalSteps: Int { if case .install = self { 3 } else if case .reinstallAfterUninstall = self { 3 } else { 2 } }
    public var isUninstall: Bool { if case .uninstall = self { true } else { false } }
    /// Needs the network (and therefore a launchable `ColabToolchainPreflightRoute`).
    public var requiresNetwork: Bool { !isUninstall }
    public var targetVersion: String? {
        switch self {
        case .upgrade(let v), .switchToCompatible(let v): v
        default: nil
        }
    }
}

public enum ColabToolchainStepStatus: String, Sendable, Equatable, Hashable, Codable {
    case pending, active, done, skipped, failed
}

/// Single failure vocabulary shared by the terminal script and the App error card.
public enum ColabToolchainFailureCode: String, Sendable, Equatable, Hashable, Codable {
    case networkUnreachable, proxyAuthOrRefused, uvInstallFailed, uvVersionTooOld, cliInstallFailed
    case uninstallFailed, verificationFailed, keychainAccessRequired, accountPurgeFailed
    case terminalLaunchFailed, timedOut, cancelled
}

/// Persisted as `toolchain-install.json`.
public struct ColabToolchainInstallProvenance: Sendable, Equatable, Hashable, Codable {
    public let uvInstalledByHimalaya: Bool, installedVersion: String?, updatedAt: Date, installMethod: String
    public init(uvInstalledByHimalaya: Bool, installedVersion: String?, updatedAt: Date, installMethod: String) {
        self.uvInstalledByHimalaya = uvInstalledByHimalaya; self.installedVersion = installedVersion
        self.updatedAt = updatedAt; self.installMethod = installMethod
    }
}

/// Status file written by the terminal script. `step` is the 1-based step currently executing
/// (`step > totalSteps` means all done); `operation` is `ColabToolchainOperationKind.tag`.
public struct ColabToolchainProgressSnapshot: Sendable, Equatable, Hashable, Codable {
    public let runID: String, operation: String, step: Int, totalSteps: Int, stepStates: [String]?
    public let exitCode: Int?, failureCode: ColabToolchainFailureCode?
    public let uvWasSkipped: Bool, uvToolsRemainingCount: Int?, updatedAt: Date
    public init(runID: String, operation: String, step: Int, totalSteps: Int, stepStates: [String]? = nil, exitCode: Int? = nil, failureCode: ColabToolchainFailureCode? = nil, uvWasSkipped: Bool = false, uvToolsRemainingCount: Int? = nil, updatedAt: Date) {
        self.runID = runID; self.operation = operation; self.step = step; self.totalSteps = totalSteps; self.stepStates = stepStates
        self.exitCode = exitCode; self.failureCode = failureCode; self.uvWasSkipped = uvWasSkipped
        self.uvToolsRemainingCount = uvToolsRemainingCount; self.updatedAt = updatedAt
    }
}

// MARK: - Mutation gate

public enum ComputeToolchainMutationBlockReason: Sendable, Equatable, Hashable, Codable {
    case sniperActive, modelSwapBusy, oauthActive, driveConsentActive
    case pipelineActive
    /// Uninstalling while a remote VM is lost would leave a billable VM unreachable.
    case sessionLostUninstallForbidden
}

public enum ComputeToolchainMutationGate {
    /// `nil` means the mutation may start; otherwise the explicit reason it is blocked.
    public static func blockReason(pipelineState: ColabPipelineState, isSniperActive: Bool, isModelSwapBusy: Bool, isOAuthActive: Bool, isDriveConsentActive: Bool, operation: ColabToolchainOperationKind) -> ComputeToolchainMutationBlockReason? {
        if isSniperActive { return .sniperActive }
        if isModelSwapBusy { return .modelSwapBusy }
        if isOAuthActive { return .oauthActive }
        if isDriveConsentActive { return .driveConsentActive }
        switch pipelineState {
        case .idle, .receipt, .failed: return nil
        case .sessionLost: return operation.isUninstall ? .sessionLostUninstallForbidden : nil
        case .parkedForShuttle, .handedOff: return .pipelineActive
        default: return .pipelineActive
        }
    }
}

// MARK: - Setup machine

/// Pure deterministic canvas FSM. Every `.running` state exits via completion, failure, `cancel()` or `tick` timeout;
/// callbacks carrying a stale `runID` are dropped. All mutators return whether the event was accepted.
public struct ColabToolchainSetupMachine: Sendable, Equatable {
    public enum CanvasMode: Sendable, Equatable {
        case install(isReinstallAfterUninstall: Bool, uvAlreadyPresent: Bool)
        case ready(compatibility: ColabToolchainCompatibility, source: ColabToolchainInstallSource, version: String, path: String, lastCheckedAt: Date, keychainACLNeeded: Bool)
        case needsAction(compatibility: ColabToolchainCompatibility, source: ColabToolchainInstallSource, version: String?, path: String?)
        /// `accountsPurged` gates the L2 terminal step: it only starts after the in-app purge really succeeded.
        case confirmUninstall(purgeAccounts: Bool, accountEmails: [String], isPurgingAccounts: Bool, purgeError: ColabToolchainFailureCode?, accountsPurged: Bool)
        case running(runID: String, operation: ColabToolchainOperationKind, steps: [ColabToolchainStepStatus], startedAt: Date, consecutiveOKProbes: Int, isDegradedToStageFooter: Bool, exitCode: Int?, logPath: String?)
        case completed(operation: ColabToolchainOperationKind, recoveredAccountEmail: String?, hasActiveAccount: Bool, keychainACLNeeded: Bool, showUVManualCleanupHint: Bool, didPurgeAccounts: Bool)
        case failed(operation: ColabToolchainOperationKind, code: ColabToolchainFailureCode, logPath: String?)
    }

    public private(set) var canvas: CanvasMode
    /// `nil` until an uninstall completes; then whether it also purged accounts (drives reinstall copy and the install canvas flag).
    public private(set) var lastUninstallPurgedAccounts: Bool?
    private var purgeRunID: String?
    /// Source captured when the uninstall page opens; lets a dual install (e.g. Homebrew `colab` left behind) still count as uninstalled.
    public private(set) var previousSource: ColabToolchainInstallSource = .unknown
    /// True once a snapshot for the current run arrived: the terminal is alive, so only its exit code may complete the run.
    public private(set) var hasObservedProgress = false
    private var uvToolsRemainingCount: Int?

    public init(canvas: CanvasMode, lastUninstallPurgedAccounts: Bool? = nil) {
        self.canvas = canvas; self.lastUninstallPurgedAccounts = lastUninstallPurgedAccounts
    }

    public init(report: ComputeToolchainReport, now: Date) {
        self.canvas = .install(isReinstallAfterUninstall: false, uvAlreadyPresent: false)
        resolve(report, now: now)
    }

    // MARK: Inspection

    /// Passive re-inspection: never yanks a running, completed or uninstall-confirmation canvas.
    @discardableResult
    public mutating func refresh(report: ComputeToolchainReport, now: Date) -> Bool {
        switch canvas {
        case .running, .completed, .confirmUninstall: return false
        default: resolve(report, now: now); return true
        }
    }

    /// User-driven exit from completed / failed / uninstall pages (also "重新安装…" after an uninstall).
    @discardableResult
    public mutating func returnToOverview(report: ComputeToolchainReport, now: Date) -> Bool {
        if case .running = canvas { return false }
        purgeRunID = nil
        resolve(report, now: now); return true
    }

    private mutating func resolve(_ report: ComputeToolchainReport, now: Date) {
        let c = report.compatibility
        switch c {
        case .notInstalled:
            canvas = .install(isReinstallAfterUninstall: lastUninstallPurgedAccounts != nil, uvAlreadyPresent: report.uvExecutablePath != nil)
            return
        case .compatible(let v), .compatibleUnverified(let v):
            if report.isColabCLIReady, let path = report.colabExecutablePath {
                canvas = .ready(compatibility: c, source: report.installSource, version: v, path: path, lastCheckedAt: now, keychainACLNeeded: report.isKeyringTimedOut || !report.isKeyringAvailable)
                lastUninstallPurgedAccounts = nil; return
            }
        default: break
        }
        canvas = .needsAction(compatibility: c, source: report.installSource, version: c.version ?? report.colabVersion, path: report.colabExecutablePath)
        lastUninstallPurgedAccounts = nil
    }

    // MARK: Uninstall confirmation (L1 / L2)

    @discardableResult
    public mutating func openUninstall(accountEmails: [String]) -> Bool {
        switch canvas {
        case .ready(_, let source, _, _, _, _), .needsAction(_, let source, _, _):
            previousSource = source
            canvas = .confirmUninstall(purgeAccounts: false, accountEmails: accountEmails, isPurgingAccounts: false, purgeError: nil, accountsPurged: false)
            return true
        default: return false
        }
    }

    /// Toggles L1 ↔ L2. Frozen while purging or once accounts are already purged (that cannot be undone).
    @discardableResult
    public mutating func setPurgeAccounts(_ purge: Bool) -> Bool {
        guard case .confirmUninstall(_, let emails, false, _, false) = canvas else { return false }
        canvas = .confirmUninstall(purgeAccounts: purge, accountEmails: emails, isPurgingAccounts: false, purgeError: nil, accountsPurged: false)
        return true
    }

    @discardableResult
    public mutating func beginPurge(runID: String) -> Bool {
        guard !runID.isEmpty, case .confirmUninstall(true, let emails, false, _, false) = canvas else { return false }
        purgeRunID = runID
        canvas = .confirmUninstall(purgeAccounts: true, accountEmails: emails, isPurgingAccounts: true, purgeError: nil, accountsPurged: false)
        return true
    }

    /// The caller must bound the backend purge itself (finish with `.timedOut`) or let the user `cancelPurge()`.
    @discardableResult
    public mutating func finishPurge(runID: String, error: ColabToolchainFailureCode?) -> Bool {
        guard runID == purgeRunID, case .confirmUninstall(true, let emails, true, _, _) = canvas else { return false }
        purgeRunID = nil
        canvas = .confirmUninstall(purgeAccounts: true, accountEmails: emails, isPurgingAccounts: false, purgeError: error, accountsPurged: error == nil)
        return true
    }

    @discardableResult
    public mutating func cancelPurge() -> Bool {
        guard case .confirmUninstall(true, let emails, true, _, _) = canvas else { return false }
        purgeRunID = nil
        canvas = .confirmUninstall(purgeAccounts: true, accountEmails: emails, isPurgingAccounts: false, purgeError: .cancelled, accountsPurged: false)
        return true
    }

    // MARK: Run lifecycle

    @discardableResult
    public mutating func begin(_ op: ColabToolchainOperationKind, runID: String, now: Date, logPath: String? = nil) -> Bool {
        guard !runID.isEmpty, canBegin(op) else { return false }
        var steps = [ColabToolchainStepStatus](repeating: .pending, count: op.totalSteps)
        steps[0] = .active
        uvToolsRemainingCount = nil; purgeRunID = nil; hasObservedProgress = false
        canvas = .running(runID: runID, operation: op, steps: steps, startedAt: now, consecutiveOKProbes: 0, isDegradedToStageFooter: false, exitCode: nil, logPath: logPath)
        return true
    }

    private func canBegin(_ op: ColabToolchainOperationKind) -> Bool {
        switch (canvas, op) {
        case (.install, .install), (.install, .reinstallAfterUninstall): return true
        case (.ready, .upgrade), (.ready, .switchToCompatible), (.ready, .repair),
             (.needsAction, .upgrade), (.needsAction, .switchToCompatible), (.needsAction, .repair): return true
        case (.confirmUninstall(let purge, _, false, _, let purged), .uninstall(let want)): return purge == want && (!want || purged)
        case (.failed(let failedOp, _, _), _): return failedOp == op
        default: return false
        }
    }

    @discardableResult
    public mutating func apply(_ snapshot: ColabToolchainProgressSnapshot) -> Bool {
        guard case .running(let id, let op, let steps, let started, let ok, let degraded, let prevExit, let log) = canvas,
              snapshot.runID == id, snapshot.operation == op.tag else { return false }
        if let code = snapshot.failureCode { canvas = .failed(operation: op, code: code, logPath: log); return true }
        if let exit = snapshot.exitCode, exit != 0 { canvas = .failed(operation: op, code: Self.defaultFailure(op), logPath: log); return true }
        uvToolsRemainingCount = snapshot.uvToolsRemainingCount; hasObservedProgress = true
        let exit = snapshot.exitCode ?? prevExit
        canvas = .running(runID: id, operation: op, steps: Self.steps(from: snapshot, count: steps.count, finished: exit == 0), startedAt: started, consecutiveOKProbes: ok, isDegradedToStageFooter: degraded, exitCode: exit, logPath: log)
        return true
    }

    /// `uvInstalledByHimalaya`/`uvIsHomebrewManaged` come from provenance + inspection; the L3 hint shows only when Himalaya
    /// installed a non-Homebrew `uv` and no other `uv tool` remains (shared `uv` is never nagged about).
    /// Green requires: probe matches the operation's expected end state AND (exit code 0 OR two consecutive passing probes).
    @discardableResult
    public mutating func reportProbe(runID: String, report: ComputeToolchainReport, activeAccountEmail: String?, uvInstalledByHimalaya: Bool = false, uvIsHomebrewManaged: Bool = false) -> Bool {
        guard case .running(let id, let op, let steps, let started, let ok, let degraded, let exit, let log) = canvas, runID == id else { return false }
        guard Self.probeSatisfied(op, report, previousSource: previousSource, exitCode: exit) else {
            if exit == 0 { canvas = .failed(operation: op, code: .verificationFailed, logPath: log) }
            else { canvas = .running(runID: id, operation: op, steps: steps, startedAt: started, consecutiveOKProbes: 0, isDegradedToStageFooter: degraded, exitCode: exit, logPath: log) }
            return true
        }
        // A live terminal (repair, or any observed snapshot) must finish with exit 0; stale on-disk probes never complete it.
        let needsExit = op == .repair || hasObservedProgress
        guard exit == 0 || (!needsExit && ok + 1 >= 2) else {
            canvas = .running(runID: id, operation: op, steps: steps, startedAt: started, consecutiveOKProbes: ok + 1, isDegradedToStageFooter: degraded, exitCode: exit, logPath: log)
            return true
        }
        let purgedBefore = lastUninstallPurgedAccounts ?? false
        let isInstall = op == .install || op == .reinstallAfterUninstall
        switch op {
        case .uninstall(let purge): lastUninstallPurgedAccounts = purge
        default: lastUninstallPurgedAccounts = nil
        }
        canvas = .completed(
            operation: op,
            recoveredAccountEmail: isInstall && !purgedBefore ? activeAccountEmail : nil,
            hasActiveAccount: activeAccountEmail != nil,
            keychainACLNeeded: !op.isUninstall && (report.isKeyringTimedOut || !report.isKeyringAvailable),
            showUVManualCleanupHint: op.isUninstall && uvInstalledByHimalaya && !uvIsHomebrewManaged && uvToolsRemainingCount == 0,
            didPurgeAccounts: op.isUninstall ? lastUninstallPurgedAccounts == true : isInstall && purgedBefore)
        return true
    }

    /// Infra-detected failure (e.g. `.terminalLaunchFailed`).
    @discardableResult
    public mutating func reportFailure(runID: String, code: ColabToolchainFailureCode) -> Bool {
        guard case .running(let id, let op, _, _, _, _, _, let log) = canvas, runID == id else { return false }
        canvas = .failed(operation: op, code: code, logPath: log); return true
    }

    @discardableResult
    public mutating func setStageFooterDegraded(_ degraded: Bool) -> Bool {
        guard case .running(let id, let op, let steps, let started, let ok, _, let exit, let log) = canvas else { return false }
        canvas = .running(runID: id, operation: op, steps: steps, startedAt: started, consecutiveOKProbes: ok, isDegradedToStageFooter: degraded, exitCode: exit, logPath: log)
        return true
    }

    /// Time-driven exit: a run older than `maxWaitingDurationSeconds` fails with `.timedOut`.
    @discardableResult
    public mutating func tick(now: Date) -> Bool {
        guard case .running(_, let op, _, let started, _, _, _, let log) = canvas,
              now.timeIntervalSince(started) >= Double(ColabToolchainPolicy.maxWaitingDurationSeconds) else { return false }
        canvas = .failed(operation: op, code: .timedOut, logPath: log); return true
    }

    /// User Cancel: aborts a running operation or an in-flight account purge.
    @discardableResult
    public mutating func cancel() -> Bool {
        if case .running(_, let op, _, _, _, _, _, let log) = canvas { canvas = .failed(operation: op, code: .cancelled, logPath: log); return true }
        return cancelPurge()
    }

    // MARK: Helpers

    static func defaultFailure(_ op: ColabToolchainOperationKind) -> ColabToolchainFailureCode { op.isUninstall ? .uninstallFailed : .cliInstallFailed }

    static func probeSatisfied(_ op: ColabToolchainOperationKind, _ report: ComputeToolchainReport, previousSource: ColabToolchainInstallSource, exitCode: Int?) -> Bool {
        switch op {
        case .uninstall:
            if report.colabExecutablePath == nil && report.compatibility == .notInstalled { return true }
            // Another (external) `colab` remains: accept only after a clean exit, when the managed install is demonstrably gone.
            return exitCode == 0 && (previousSource == .uvManaged || previousSource == .pipx) && report.installSource != previousSource
        default:
            guard report.isColabCLIReady, report.compatibility.isHealthy else { return false }
            guard let target = op.targetVersion else { return true }
            guard let want = ColabToolchainVersion(target), let have = ColabToolchainVersion(report.compatibility.version) else { return false }
            return want == have
        }
    }

    static func steps(from s: ColabToolchainProgressSnapshot, count: Int, finished: Bool) -> [ColabToolchainStepStatus] {
        if let raw = s.stepStates, raw.count == count {
            let parsed = raw.compactMap(ColabToolchainStepStatus.init(rawValue:))
            if parsed.count == count { return parsed }
        }
        let current = finished ? count + 1 : (s.totalSteps == count ? min(max(s.step, 1), count + 1) : 1)
        return (1...count).map { $0 < current ? .done : $0 == current ? .active : .pending }
    }
}

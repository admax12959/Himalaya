public import Foundation
public import HimalayaCore
import Darwin
import os

public struct ManagedSingBoxStatus: Sendable, Equatable {
    public let engineState: ManagedSingBoxMachine.State
    public let isInstalled: Bool
    public let version: SingBoxVersion?
    public let isRunning: Bool
    public let runningPID: Int32?
    public let hasValidConfig: Bool
    public let isLaunchAgentEnabled: Bool
    public let isManuallyPaused: Bool
    public let localImportCandidatePath: String?

    public init(
        isInstalled: Bool,
        version: SingBoxVersion?,
        isRunning: Bool,
        runningPID: Int32?,
        hasValidConfig: Bool,
        isLaunchAgentEnabled: Bool,
        isManuallyPaused: Bool,
        localImportCandidatePath: String?,
        engineState: ManagedSingBoxMachine.State? = nil
    ) {
        self.isInstalled = isInstalled
        self.version = version
        self.isRunning = isRunning
        self.runningPID = runningPID
        self.hasValidConfig = hasValidConfig
        self.isLaunchAgentEnabled = isLaunchAgentEnabled
        self.isManuallyPaused = isManuallyPaused
        self.localImportCandidatePath = localImportCandidatePath
        self.engineState = engineState ?? Self.deriveEngineState(
            isInstalled: isInstalled,
            isRunning: isRunning,
            runningPID: runningPID,
            hasValidConfig: hasValidConfig,
            isManuallyPaused: isManuallyPaused
        )
    }

    public static func deriveEngineState(
        isInstalled: Bool,
        isRunning: Bool,
        runningPID: Int32?,
        hasValidConfig: Bool,
        isManuallyPaused: Bool,
        listenPort: UInt16 = 2081
    ) -> ManagedSingBoxMachine.State {
        guard isInstalled else {
            return .notInstalled
        }
        if isRunning, let pid = runningPID {
            return .running(pid: pid, port: listenPort)
        }
        return .stopped(hasValidConfig: hasValidConfig, manuallyPaused: isManuallyPaused)
    }
}

public enum ManagedSingBoxError: Error, Sendable, Equatable, LocalizedError {
    case binaryNotInstalled
    case invalidBinary(String)
    case localBinaryNotFound
    case downloadFailed(String)
    case subscriptionFetchFailed(String)
    case configValidationFailed(String)
    case processStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotInstalled: return "sing-box is not installed"
        case .invalidBinary(let msg): return "Invalid sing-box binary: \(msg)"
        case .localBinaryNotFound: return "No local sing-box binary found"
        case .downloadFailed(let msg): return "Download failed: \(msg)"
        case .subscriptionFetchFailed(let msg): return "Subscription fetch failed: \(msg)"
        case .configValidationFailed(let msg): return "Config check failed: \(msg)"
        case .processStartFailed(let msg): return "Failed to start sing-box: \(msg)"
        }
    }
}

/// Manages the isolated sing-box subprocess, config compilation/validation, binary install/import, and LaunchAgent.
/// Internally drives `HimalayaCore.ManagedSingBoxMachine` for explicit finite-state lifecycle management.
public actor ManagedSingBoxController {
    internal static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ManagedSingBoxController")

    public let paths: AppSupportPaths
    public let localCandidatePaths: [String]
    public let logMaxBytes: Int
    public let logRetainBytes: Int

    internal var machine = ManagedSingBoxMachine(initialState: .notInstalled)
    internal var activeListenPort: UInt16 = 2081

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        localCandidatePaths: [String]? = nil,
        logMaxBytes: Int = 20 * 1024 * 1024,
        logRetainBytes: Int = 2 * 1024 * 1024
    ) {
        self.paths = paths
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.localCandidatePaths = localCandidatePaths ?? [
            "\(home)/.local/bin/sing-box",
            "/opt/homebrew/bin/sing-box",
            "/usr/local/bin/sing-box"
        ]
        self.logMaxBytes = logMaxBytes
        self.logRetainBytes = logRetainBytes
    }

    public func currentEngineState() -> ManagedSingBoxMachine.State {
        machine.state
    }

    public func inspectStatus() async -> ManagedSingBoxStatus {
        let isInstalled = FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path)
        let version = isInstalled ? await probeBinaryVersion(at: paths.singBoxBinaryURL) : nil
        let pid = await verifiedRunningPID()
        let hasConfig = FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path)
        let launchAgentExists = FileManager.default.fileExists(atPath: paths.singBoxLaunchAgentPlistURL.path)
        let paused = FileManager.default.fileExists(atPath: paths.singBoxAutostartPausedURL.path)
        let localCandidate = findLocalSingBoxCandidate()

        reconcileMachineState(
            isInstalled: isInstalled,
            hasConfig: hasConfig,
            isPaused: paused,
            runningPID: pid
        )

        return ManagedSingBoxStatus(
            isInstalled: isInstalled,
            version: version,
            isRunning: pid != nil,
            runningPID: pid,
            hasValidConfig: hasConfig,
            isLaunchAgentEnabled: launchAgentExists,
            isManuallyPaused: paused,
            localImportCandidatePath: localCandidate,
            engineState: machine.state
        )
    }

    public func findLocalSingBoxCandidate() -> String? {
        let fm = FileManager.default
        for candidate in localCandidatePaths {
            if candidate == paths.singBoxBinaryURL.path { continue }
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public func probeBinaryVersion(at binaryURL: URL) async -> SingBoxVersion? {
        let result = await AsyncProcessRunner.run(
            executable: binaryURL,
            arguments: ["version"],
            timeout: .seconds(5)
        )
        guard result.exitCode == 0 else {
            if result.timedOut {
                Self.logger.warning("Timed out probing sing-box version at \(binaryURL.path, privacy: .public)")
            }
            return nil
        }
        return SingBoxVersion.parse(from: result.stdout + "\n" + result.stderr)
    }

    /// Compiles, validates with `sing-box check -c <staged>`, backs up last-good config, and atomically replaces `config.json`.
    /// Deliberately omits compile-time system DNS pre-resolution (`node-hosts`) so poisoned host DNS responses
    /// are never baked into `config.json`.
    /// On failure, preserves any existing `config.json` untouched and records `.failed(..., reason: .validationFailed)`.
    public func compileValidateAndInstallConfig(
        profile: SingBoxProfileConfig
    ) async throws -> String {
        try paths.ensureBaseDirectories()
        guard FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path) else {
            _ = machine.transition(event: .binaryRemoved)
            throw ManagedSingBoxError.binaryNotInstalled
        }

        if (1...65535).contains(profile.listenPort) {
            activeListenPort = UInt16(profile.listenPort)
        }

        let hasExistingConfig = FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path)
        let isPaused = FileManager.default.fileExists(atPath: paths.singBoxAutostartPausedURL.path)
        let runningPID = await verifiedRunningPID()
        reconcileMachineState(
            isInstalled: true,
            hasConfig: hasExistingConfig,
            isPaused: isPaused,
            runningPID: runningPID
        )

        _ = machine.transition(event: .beginValidate)
        AppLogCenter.shared.info(
            category: .singBox,
            source: "ManagedSingBoxController",
            "Compiling sing-box config (nodes=\(profile.parsedNodes.count), port=\(profile.listenPort), mode=\(profile.routingMode.rawValue))"
        )

        let version = await probeBinaryVersion(at: paths.singBoxBinaryURL) ?? .v1_14

        let compiledJSON: String
        do {
            compiledJSON = try SingBoxTemplateCompiler.compile(
                profile: profile,
                singBoxVersion: version
            )
        } catch {
            _ = machine.transition(event: .validationFailed)
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Failed compiling sing-box config: \(error.localizedDescription)"
            )
            throw error
        }

        let stagedURL = paths.singBoxConfigDirectoryURL
            .appendingPathComponent(".config.staged.\(UUID().uuidString).json", isDirectory: false)
        defer {
            Self.removeItemIfExists(at: stagedURL, label: "staged sing-box config")
        }

        do {
            try AtomicFileStore.writeAtomically(Data(compiledJSON.utf8), to: stagedURL, permissions: 0o600)
        } catch {
            _ = machine.transition(event: .validationFailed)
            AppLogCenter.shared.error(
                category: .storage,
                source: "ManagedSingBoxController",
                "Failed staging sing-box config: \(error.localizedDescription)"
            )
            throw error
        }

        let check = await AsyncProcessRunner.run(
            executable: paths.singBoxBinaryURL,
            arguments: ["check", "-c", stagedURL.path],
            timeout: .seconds(10)
        )
        guard check.exitCode == 0 else {
            _ = machine.transition(event: .validationFailed)
            let errText = (check.stderr.isEmpty ? check.stdout : check.stderr)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = check.timedOut
                ? "sing-box check timed out"
                : (errText.isEmpty ? "exit \(check.exitCode)" : errText)
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "sing-box config check failed: \(detail)"
            )
            throw ManagedSingBoxError.configValidationFailed(detail)
        }

        // Backup existing valid config before atomic promotion
        if FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path) {
            do {
                let existingData = try AtomicFileStore.readData(at: paths.singBoxConfigURL)
                if !existingData.isEmpty {
                    try AtomicFileStore.writeAtomically(
                        existingData,
                        to: paths.singBoxLastGoodConfigURL,
                        permissions: 0o600
                    )
                }
            } catch {
                Self.logger.error("Failed backing up previous good config: \(error.localizedDescription, privacy: .public)")
                AppLogCenter.shared.warning(
                    category: .storage,
                    source: "ManagedSingBoxController",
                    "Failed backing up previous good sing-box config: \(error.localizedDescription)"
                )
            }
        }

        do {
            try AtomicFileStore.writeAtomically(Data(compiledJSON.utf8), to: paths.singBoxConfigURL, permissions: 0o600)
        } catch {
            _ = machine.transition(event: .validationFailed)
            AppLogCenter.shared.error(
                category: .storage,
                source: "ManagedSingBoxController",
                "Failed installing validated sing-box config: \(error.localizedDescription)"
            )
            throw error
        }

        _ = machine.transition(event: .validationSucceeded)
        AppLogCenter.shared.info(
            category: .singBox,
            source: "ManagedSingBoxController",
            "Validated and installed sing-box config (v\(version.displayString), port=\(profile.listenPort))"
        )
        return compiledJSON
    }

    public func readCurrentConfigText() -> String? {
        guard FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path) else {
            return nil
        }
        do {
            let data = try AtomicFileStore.readData(at: paths.singBoxConfigURL)
            return String(data: data, encoding: .utf8)
        } catch {
            Self.logger.error("Failed reading current sing-box config: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - State Machine Reconciliation

    internal func reconcileMachineState(
        isInstalled: Bool,
        hasConfig: Bool,
        isPaused: Bool,
        runningPID: Int32?
    ) {
        guard isInstalled else {
            if machine.state != .notInstalled {
                _ = machine.transition(event: .binaryRemoved)
            }
            return
        }

        switch machine.state {
        case .installing, .validating:
            // Preserve active in-flight state transitions
            return

        case .notInstalled:
            _ = machine.transition(event: .beginInstall)
            _ = machine.transition(event: .installSucceeded(hasExistingConfig: hasConfig))
            if let pid = runningPID, hasConfig {
                _ = machine.transition(event: .startRequested(pid: pid, port: activeListenPort))
            } else if isPaused {
                _ = machine.transition(event: .stopRequested)
            }

        case .stopped(let hadConfig, let wasPaused):
            if !hasConfig && hadConfig {
                _ = machine.transition(event: .binaryRemoved)
                _ = machine.transition(event: .beginInstall)
                _ = machine.transition(event: .installSucceeded(hasExistingConfig: false))
                if isPaused {
                    _ = machine.transition(event: .stopRequested)
                }
                return
            }
            if hasConfig && !hadConfig {
                _ = machine.transition(event: .beginValidate)
                _ = machine.transition(event: .validationSucceeded)
            }
            if let pid = runningPID, hasConfig {
                _ = machine.transition(event: .startRequested(pid: pid, port: activeListenPort))
            } else if isPaused && !wasPaused {
                _ = machine.transition(event: .stopRequested)
            }

        case .running(let currentPID, _):
            if let pid = runningPID {
                if pid != currentPID {
                    _ = machine.transition(event: .processExited(unexpected: true))
                    _ = machine.transition(event: .watchdogTick(pid: pid, port: activeListenPort))
                }
            } else {
                _ = machine.transition(event: .processExited(unexpected: !isPaused))
            }

        case .failed(let hadGood, let reason):
            if let pid = runningPID, hasConfig {
                if reason == .installFailed {
                    _ = machine.transition(event: .beginInstall)
                    _ = machine.transition(event: .installSucceeded(hasExistingConfig: true))
                } else if !hadGood {
                    _ = machine.transition(event: .beginValidate)
                    _ = machine.transition(event: .validationSucceeded)
                }
                _ = machine.transition(event: .startRequested(pid: pid, port: activeListenPort))
            }
        }
    }

    internal static func removeItemIfExists(at url: URL, label: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        do {
            try fm.removeItem(at: url)
        } catch {
            logger.error("Failed to remove \(label, privacy: .public) at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Public IPv4 Filter (excludes loopback/private/link-local/CGNAT/FakeIP)

    public static func isPublicIPv4(_ ipHostOrder: UInt32) -> Bool {
        let a = (ipHostOrder >> 24) & 0xFF
        let b = (ipHostOrder >> 16) & 0xFF
        if a == 0 || a == 10 || a == 127 { return false } // 0/8, 10/8, 127/8
        if a == 100 && (b >= 64 && b <= 127) { return false } // 100.64.0.0/10 CGNAT
        if a == 169 && b == 254 { return false } // 169.254.0.0/16 link-local
        if a == 172 && (b >= 16 && b <= 31) { return false } // 172.16.0.0/12
        if a == 192 && b == 168 { return false } // 192.168.0.0/16
        if FakeIPTable.isFakeIP(ipHostOrder) { return false } // 198.18.0.0/15 FakeIP
        if a >= 224 { return false } // multicast / reserved
        return true
    }

    // MARK: - Subprocess Helper

    public struct SubprocessResult: Sendable, Equatable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String

        public init(exitCode: Int32, stdout: String, stderr: String) {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    nonisolated public func runSubprocessSync(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) -> SubprocessResult {
        let output = AsyncProcessRunner.runSync(
            executable: executable,
            arguments: arguments,
            environment: environment
        )
        return SubprocessResult(
            exitCode: output.exitCode,
            stdout: output.stdout,
            stderr: output.stderr
        )
    }
}

import AppKit
import Darwin
public import Foundation
public import HimalayaCore

/// Discovered local Antigravity CLI (`agy`) binary metadata.
public struct DiscoveredAgyCLI: Codable, Sendable, Equatable, Hashable {
    public let path: String

    public init(path: String) {
        self.path = path
    }

    public var url: URL {
        URL(fileURLWithPath: path, isDirectory: false)
    }
}

/// Read-only discovery helper for the Antigravity CLI (`agy`) binary.
/// Never executes the discovered binary during scanning.
public enum AgyCLIDiscovery {
    public static func defaultSearchPaths(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var candidates: [String] = [
            homeDirectory.appendingPathComponent(".local/bin/agy", isDirectory: false).standardizedFileURL.path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]
        if let rawPath = environment["PATH"], !rawPath.isEmpty {
            for dir in rawPath.split(separator: ":") {
                let trimmed = String(dir).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let candidate = URL(fileURLWithPath: trimmed, isDirectory: true)
                    .appendingPathComponent("agy", isDirectory: false)
                    .standardizedFileURL.path
                candidates.append(candidate)
            }
        }

        var deduplicated: [String] = []
        var seen: Set<String> = []
        for path in candidates {
            if seen.insert(path).inserted {
                deduplicated.append(path)
            }
        }
        return deduplicated
    }

    public static func discover(
        searchPaths: [String]? = nil
    ) -> DiscoveredAgyCLI? {
        let fm = FileManager.default
        let paths = searchPaths ?? defaultSearchPaths()
        for candidate in paths {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate, isDirectory: &isDir),
                  !isDir.boolValue,
                  fm.isExecutableFile(atPath: candidate) else {
                continue
            }
            return DiscoveredAgyCLI(path: candidate)
        }
        return nil
    }
}

public enum AgyCLILaunchError: LocalizedError, Sendable, Equatable {
    case invalidProxyConfiguration(ProxyConfigValidationError)
    case invalidLaunchOverrides(AntigravityLaunchOverrideValidationError)
    case invalidExecutablePath(String)
    case invalidPIDFilePath(String)
    case terminalAppNotFound
    case preferredTerminalNotFound(AgyTerminalPreference)
    case scriptWriteFailed(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProxyConfiguration(let error):
            return "Invalid proxy configuration: \(error)"
        case .invalidLaunchOverrides(let error):
            return DirectOriginalEngineError.describeOverrideError(error)
        case .invalidExecutablePath(let path):
            return "Invalid agy CLI executable path: \(path)"
        case .invalidPIDFilePath(let path):
            return "Invalid CLI PID file path: \(path)"
        case .terminalAppNotFound:
            return "macOS Terminal.app could not be located"
        case .preferredTerminalNotFound(let preference):
            return "Selected terminal app (\(preference.rawValue)) could not be located"
        case .scriptWriteFailed(let detail):
            return "Failed preparing Terminal launch script: \(detail)"
        case .launchFailed(let detail):
            return "Failed opening Terminal for agy: \(detail)"
        }
    }
}

/// Read-only readiness report for Probe 5 (`.cli` target): verifies `agy` executable availability
/// and selected terminal application availability without executing `agy` or launching terminals.
public struct AgyCLIReadinessReport: Sendable, Equatable, Hashable {
    public let executablePath: String?
    public let executableFound: Bool
    public let isExecutable: Bool
    public let terminalPreference: AgyTerminalPreference
    public let resolvedTerminalURL: URL?
    public let overrideValidationError: AntigravityLaunchOverrideValidationError?

    public init(
        executablePath: String?,
        executableFound: Bool,
        isExecutable: Bool,
        terminalPreference: AgyTerminalPreference,
        resolvedTerminalURL: URL?,
        overrideValidationError: AntigravityLaunchOverrideValidationError? = nil
    ) {
        self.executablePath = executablePath
        self.executableFound = executableFound
        self.isExecutable = isExecutable
        self.terminalPreference = terminalPreference
        self.resolvedTerminalURL = resolvedTerminalURL
        self.overrideValidationError = overrideValidationError
    }

    public var isReady: Bool {
        overrideValidationError == nil
            && executableFound
            && isExecutable
            && resolvedTerminalURL != nil
    }

    public var failureSummary: String? {
        if let overrideValidationError {
            return DirectOriginalEngineError.describeOverrideError(overrideValidationError)
        }
        if executablePath == nil || !executableFound {
            return "未检测到 agy CLI 可执行文件"
        }
        if !isExecutable {
            return "agy CLI 缺少可执行权限"
        }
        if resolvedTerminalURL == nil {
            return "未找到所选终端应用（\(terminalPreference.rawValue)）"
        }
        return nil
    }
}

/// Deterministic, shell-safe launch plan for running `agy` in an interactive terminal
/// (supporting first-run OAuth login and normal CLI sessions) under Himalaya's routing topology.
public struct AgyCLILaunchPlan: Sendable, Equatable {
    public let executablePath: String
    public let arguments: [String]
    public let routeSummary: String
    public let environment: [String: String]
    public let unsetKeys: [String]
    public let terminalPreference: AgyTerminalPreference
    public let pidFileURL: URL?
    /// Single-line POSIX `env` command safe to copy into zsh, bash, fish, iTerm2, Ghostty, or Warp.
    public let shellCommand: String
    /// Self-cleaning `#!/bin/zsh` wrapper script opened by the selected macOS terminal application.
    public let terminalScriptContents: String

    public init(
        executablePath: String,
        arguments: [String] = [],
        routeSummary: String,
        environment: [String: String],
        unsetKeys: [String],
        terminalPreference: AgyTerminalPreference = .systemDefault,
        pidFileURL: URL? = nil,
        shellCommand: String,
        terminalScriptContents: String
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.routeSummary = routeSummary
        self.environment = environment
        self.unsetKeys = unsetKeys
        self.terminalPreference = terminalPreference
        self.pidFileURL = pidFileURL
        self.shellCommand = shellCommand
        self.terminalScriptContents = terminalScriptContents
    }

    /// Deterministically sorted `KEY=quotedValue` lines for preview in the Parameters Sheet.
    public var environmentPreviewLines: [String] {
        environment
            .sorted { lhs, rhs in
                let ci = lhs.key.localizedCaseInsensitiveCompare(rhs.key)
                if ci != .orderedSame { return ci == .orderedAscending }
                return lhs.key < rhs.key
            }
            .map { "\($0.key)=\(AgyCLILauncher.shellQuote($0.value))" }
    }
}

/// Safe, exact-PID graceful stopper for a Himalaya-launched `agy` CLI session.
///
/// Hard Host Safety guarantees (`AGENTS.md`):
/// - Signals ONLY the exact tracked PID read from Himalaya's ephemeral `0700` PID file via `SIGTERM`.
/// - Uses injectable `signalSender` and `isPIDAlive` closures so tests never signal real host processes.
/// - NEVER invokes `pkill` / `killall` and NEVER escalates automatically to `SIGKILL`.
public struct AgyCLISessionStopper: Sendable {
    public typealias SignalSender = @Sendable (Int32, Int32) -> Int32
    public typealias PIDAliveChecker = @Sendable (Int32) -> Bool

    public static let defaultTimeout: Duration = .seconds(5)
    public static let defaultPollInterval: Duration = .milliseconds(100)

    private let signalSender: SignalSender
    private let isPIDAlive: PIDAliveChecker

    public init(
        signalSender: @escaping SignalSender,
        isPIDAlive: @escaping PIDAliveChecker
    ) {
        self.signalSender = signalSender
        self.isPIDAlive = isPIDAlive
    }

    public static func live() -> AgyCLISessionStopper {
        AgyCLISessionStopper(
            signalSender: { pid, signal in Darwin.kill(pid, signal) },
            isPIDAlive: OriginalAppConflictDetector.liveIsPIDAlive
        )
    }

    /// Sends exact-PID `SIGTERM` to a Himalaya-tracked CLI PID, polls until exit or bounded timeout,
    /// and cleans up `pidFileURL` once the process has exited.
    public func stopSession(
        pid: Int32,
        pidFileURL: URL? = nil,
        timeout: Duration = AgyCLISessionStopper.defaultTimeout,
        pollInterval: Duration = AgyCLISessionStopper.defaultPollInterval
    ) async throws -> GracefulStopOutcome {
        try Task.checkCancellation()
        guard pid > 0 else {
            return .invalidPID(pid)
        }
        guard isPIDAlive(pid) else {
            if let pidFileURL {
                AgyCLILauncher.removePIDFile(at: pidFileURL)
            }
            return .alreadyExited(pid: pid)
        }

        let rc = signalSender(pid, SIGTERM)
        try Task.checkCancellation()
        if rc != 0 {
            if !isPIDAlive(pid) {
                if let pidFileURL {
                    AgyCLILauncher.removePIDFile(at: pidFileURL)
                }
                return .alreadyExited(pid: pid)
            }
            return .requestRejected(pid: pid)
        }

        let effectivePoll = pollInterval > .zero ? pollInterval : .milliseconds(25)
        let deadline = ContinuousClock.now.advanced(by: timeout > .zero ? timeout : .zero)

        while isPIDAlive(pid) {
            try Task.checkCancellation()
            if ContinuousClock.now >= deadline {
                return .timedOutStillRunning(pid: pid)
            }
            try await Task.sleep(for: effectivePoll)
        }

        if let pidFileURL {
            AgyCLILauncher.removePIDFile(at: pidFileURL)
        }
        return .terminated(pid: pid)
    }
}

/// Builds topology-aware `agy` CLI launch plans and opens an interactive macOS terminal session
/// via a self-cleaning `0700` `.command` script (zero AppleScript Automation prompts).
public enum AgyCLILauncher {
    public typealias TerminalAppResolver = @Sendable (AgyTerminalPreference) -> URL?
    public typealias FileStatusChecker = @Sendable (String) -> (exists: Bool, isDirectory: Bool, isExecutable: Bool)

    public static let defaultTerminalAppURL = URL(
        fileURLWithPath: "/System/Applications/Utilities/Terminal.app",
        isDirectory: true
    )

    public static let defaultFileStatusChecker: FileStatusChecker = { path in
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: path, isDirectory: &isDir)
        let executable = exists && !isDir.boolValue && fm.isExecutableFile(atPath: path)
        return (exists: exists, isDirectory: isDir.boolValue, isExecutable: executable)
    }

    public static let defaultTerminalAppResolver: TerminalAppResolver = { preference in
        resolveTerminalAppURL(for: preference)
    }

    /// Resolves the macOS `.app` bundle URL for `preference` strictly read-only.
    public static func resolveTerminalAppURL(
        for preference: AgyTerminalPreference,
        bundleURLProvider: @Sendable (String) -> URL? = { bundleID in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        },
        fileExists: @Sendable (String) -> Bool = { path in
            FileManager.default.fileExists(atPath: path)
        }
    ) -> URL? {
        let candidates: (bundleIDs: [String], fallbackPaths: [String])
        switch preference {
        case .systemDefault, .terminal:
            candidates = (
                bundleIDs: ["com.apple.Terminal"],
                fallbackPaths: [defaultTerminalAppURL.path]
            )
        case .iTerm2:
            candidates = (
                bundleIDs: ["com.googlecode.iterm2"],
                fallbackPaths: ["/Applications/iTerm.app"]
            )
        case .ghostty:
            candidates = (
                bundleIDs: ["com.mitchellh.ghostty"],
                fallbackPaths: ["/Applications/Ghostty.app"]
            )
        case .warp:
            candidates = (
                bundleIDs: ["dev.warp.Warp-Stable", "dev.warp.Warp"],
                fallbackPaths: ["/Applications/Warp.app"]
            )
        case .kitty:
            candidates = (
                bundleIDs: ["net.kovidgoyal.kitty"],
                fallbackPaths: ["/Applications/kitty.app"]
            )
        case .alacritty:
            candidates = (
                bundleIDs: ["org.alacritty", "io.alacritty"],
                fallbackPaths: ["/Applications/Alacritty.app"]
            )
        }

        for bundleID in candidates.bundleIDs {
            if let url = bundleURLProvider(bundleID), fileExists(url.path) {
                return url.standardizedFileURL
            }
        }
        for path in candidates.fallbackPaths where fileExists(path) {
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        return nil
    }

    /// Resolves the effective `agy` executable path: validated `config.launchOverrides.customAgyPath`
    /// takes precedence over auto-discovered `discoveredPath`.
    public static func resolveEffectiveExecutablePath(
        discoveredPath: String?,
        config: ProxyConfig
    ) throws -> String? {
        let customPath: String?
        do {
            customPath = try config.launchOverrides.normalizedCustomAgyPath()
        } catch {
            throw AgyCLILaunchError.invalidLaunchOverrides(error)
        }
        if let customPath {
            return customPath
        }
        let trimmed = discoveredPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Performs a read-only CLI readiness check (binary exists & executable + selected terminal app available)
    /// for Probe 5 (`.cli` target). Never executes `agy` or opens any terminal.
    public static func checkReadiness(
        config: ProxyConfig,
        discoveredAgyCLIPath: String? = nil,
        fileChecker: FileStatusChecker = AgyCLILauncher.defaultFileStatusChecker,
        terminalAppResolver: TerminalAppResolver = AgyCLILauncher.defaultTerminalAppResolver
    ) -> AgyCLIReadinessReport {
        let preference = config.launchOverrides.agyTerminalApp
        let resolvedTerminal = terminalAppResolver(preference)

        let customPath: String?
        do throws(AntigravityLaunchOverrideValidationError) {
            customPath = try config.launchOverrides.normalizedCustomAgyPath()
            _ = try config.launchOverrides.validatedAgyArguments()
        } catch {
            return AgyCLIReadinessReport(
                executablePath: config.launchOverrides.customAgyPath,
                executableFound: false,
                isExecutable: false,
                terminalPreference: preference,
                resolvedTerminalURL: resolvedTerminal,
                overrideValidationError: error
            )
        }

        let effectivePath = customPath ?? discoveredAgyCLIPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let effectivePath, !effectivePath.isEmpty else {
            return AgyCLIReadinessReport(
                executablePath: nil,
                executableFound: false,
                isExecutable: false,
                terminalPreference: preference,
                resolvedTerminalURL: resolvedTerminal
            )
        }

        let status = fileChecker(effectivePath)
        return AgyCLIReadinessReport(
            executablePath: effectivePath,
            executableFound: status.exists && !status.isDirectory,
            isExecutable: status.isExecutable,
            terminalPreference: preference,
            resolvedTerminalURL: resolvedTerminal
        )
    }

    public static func buildLaunchPlan(
        executablePath: String,
        config: ProxyConfig,
        pidFileURL: URL? = nil
    ) throws -> AgyCLILaunchPlan {
        let customPathOverride: String?
        let customArgs: [String]
        do throws(AntigravityLaunchOverrideValidationError) {
            customPathOverride = try config.launchOverrides.normalizedCustomAgyPath()
            customArgs = try config.launchOverrides.validatedAgyArguments()
        } catch {
            throw AgyCLILaunchError.invalidLaunchOverrides(error)
        }

        let rawExec = customPathOverride ?? executablePath
        let trimmedExec = rawExec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExec.isEmpty,
              !trimmedExec.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) else {
            throw AgyCLILaunchError.invalidExecutablePath(rawExec)
        }

        if let pidFileURL {
            let pidPath = pidFileURL.path
            guard !pidPath.isEmpty,
                  !pidPath.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) else {
                throw AgyCLILaunchError.invalidPIDFilePath(pidPath)
            }
        }

        let environment: [String: String]
        do {
            environment = try DirectOriginalEngine.buildProxyEnvironment(config: config)
        } catch let engineError as DirectOriginalEngineError {
            switch engineError {
            case .invalidProxyConfiguration(let validationError):
                throw AgyCLILaunchError.invalidProxyConfiguration(validationError)
            case .invalidLaunchOverrides(let overrideError):
                throw AgyCLILaunchError.invalidLaunchOverrides(overrideError)
            case .missingBundleExecutable:
                throw AgyCLILaunchError.launchFailed(engineError.localizedDescription)
            }
        }

        let unsetKeys: [String]
        let routeSummary: String
        switch config.routingMode {
        case .direct:
            unsetKeys = DirectOriginalEngine.managedProxyEnvironmentKeys
            routeSummary = "Direct / Transparent Gateway"
        case .externalProxy:
            let host = config.formattedHostForURL
            switch config.portMode {
            case .mixed:
                unsetKeys = []
                routeSummary = "Mixed SOCKS5h + HTTP · \(host):\(config.effectiveSocksPort)"
            case .split:
                unsetKeys = []
                routeSummary = "Split SOCKS5h :\(config.effectiveSocksPort) / HTTP :\(config.effectiveHttpPort) · \(host)"
            case .socks5Only:
                unsetKeys = DirectOriginalEngine.httpOnlyProxyEnvironmentKeys
                routeSummary = "SOCKS5h-only · \(host):\(config.effectiveSocksPort)"
            }
        }

        let sortedEnv = environment.sorted { lhs, rhs in
            let ci = lhs.key.localizedCaseInsensitiveCompare(rhs.key)
            if ci != .orderedSame { return ci == .orderedAscending }
            return lhs.key < rhs.key
        }

        var tokens: [String] = ["env"]
        for key in unsetKeys {
            tokens.append("-u")
            tokens.append(key)
        }
        for (key, value) in sortedEnv {
            tokens.append("\(key)=\(shellQuote(value))")
        }
        tokens.append(shellQuote(trimmedExec))
        for arg in customArgs {
            tokens.append(shellQuote(arg))
        }

        let shellCommand = tokens.joined(separator: " ")

        let quotedBanner = shellQuote(routeSummary)
        var scriptLines: [String] = [
            "#!/bin/zsh",
            "# Ephemeral Himalaya launcher for Antigravity CLI (agy). Self-deletes immediately before exec.",
            "rm -f -- \"$0\" 2>/dev/null || true"
        ]
        if let pidFileURL {
            scriptLines.append("umask 077")
            scriptLines.append("printf '%s\\n' \"$$\" > \(shellQuote(pidFileURL.path))")
        }
        scriptLines.append("printf '\\033[1mHimalaya · agy\\033[0m (%s)\\n' \(quotedBanner)")
        scriptLines.append("printf 'First-run login opens Google OAuth automatically; use /logout inside agy to switch accounts.\\n\\n'")
        scriptLines.append("exec \(shellCommand)")
        let script = scriptLines.joined(separator: "\n")

        return AgyCLILaunchPlan(
            executablePath: trimmedExec,
            arguments: customArgs,
            routeSummary: routeSummary,
            environment: environment,
            unsetKeys: unsetKeys,
            terminalPreference: config.launchOverrides.agyTerminalApp,
            pidFileURL: pidFileURL,
            shellCommand: shellCommand,
            terminalScriptContents: script
        )
    }

    /// Allocates an isolated `0700` directory and returns an ephemeral PID file path
    /// (`agy-session-<uuid>.pid`) for tracking the exact PID of a Himalaya-launched CLI session.
    public static func makeEphemeralPIDFileURL(
        in directory: URL? = nil,
        sessionID: UUID = UUID()
    ) throws -> URL {
        let fm = FileManager.default
        let baseDir = directory ?? fm.temporaryDirectory.appendingPathComponent("himalaya-agy-runtime", isDirectory: true)
        do {
            try AtomicFileStore.rejectIfSymlink(at: baseDir)
            try fm.createDirectory(
                at: baseDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            try AtomicFileStore.rejectIfSymlink(at: baseDir)
            try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: baseDir.path)
            let pidURL = baseDir.appendingPathComponent("agy-session-\(sessionID.uuidString).pid", isDirectory: false)
            try AtomicFileStore.rejectIfSymlink(at: pidURL)
            return pidURL
        } catch {
            throw AgyCLILaunchError.scriptWriteFailed(error.localizedDescription)
        }
    }

    /// Safely reads the tracked PID written by the launched CLI wrapper using `O_NOFOLLOW` regular-file IO.
    public static func readTrackedPID(at pidFileURL: URL) -> Int32? {
        guard let data = try? AtomicFileStore.readData(at: pidFileURL),
              let text = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(trimmed), pid > 0 else {
            return nil
        }
        return pid
    }

    /// Polls `pidFileURL` cooperatively until the launched CLI wrapper writes its PID or `timeout` elapses.
    public static func waitForTrackedPID(
        at pidFileURL: URL,
        timeout: Duration = .seconds(5),
        pollInterval: Duration = .milliseconds(50)
    ) async throws -> Int32? {
        let effectivePoll = pollInterval > .zero ? pollInterval : .milliseconds(25)
        let deadline = ContinuousClock.now.advanced(by: timeout > .zero ? timeout : .zero)
        while true {
            try Task.checkCancellation()
            if let pid = readTrackedPID(at: pidFileURL) {
                return pid
            }
            if ContinuousClock.now >= deadline {
                return nil
            }
            try await Task.sleep(for: effectivePoll)
        }
    }

    /// Best-effort cleanup for an ephemeral CLI PID file (rejects symlinks before unlinking).
    public static func removePIDFile(at pidFileURL: URL) {
        guard (try? AtomicFileStore.rejectIfSymlink(at: pidFileURL)) != nil else {
            return
        }
        try? FileManager.default.removeItem(at: pidFileURL)
    }

    /// Writes the ephemeral `0700` `.command` launcher script atomically into an isolated `0700` directory.
    public static func writeEphemeralCommandScript(
        for plan: AgyCLILaunchPlan,
        in directory: URL? = nil
    ) throws -> URL {
        let fm = FileManager.default
        let baseDir = directory ?? fm.temporaryDirectory.appendingPathComponent("himalaya-agy-launch", isDirectory: true)
        do {
            try AtomicFileStore.rejectIfSymlink(at: baseDir)
            try fm.createDirectory(
                at: baseDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            try AtomicFileStore.rejectIfSymlink(at: baseDir)
            try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: baseDir.path)
            let scriptURL = baseDir.appendingPathComponent("agy-login-\(UUID().uuidString).command", isDirectory: false)
            let data = Data(plan.terminalScriptContents.utf8)
            try AtomicFileStore.writeAtomically(data, to: scriptURL, permissions: 0o700)
            return scriptURL
        } catch {
            throw AgyCLILaunchError.scriptWriteFailed(error.localizedDescription)
        }
    }

    /// Opens an interactive macOS terminal window executing `plan` using the preferred terminal app.
    /// Tests MUST inject `terminalOpener` and never launch the host `Terminal.app` or real `agy`.
    @MainActor
    @discardableResult
    public static func openInTerminal(
        plan: AgyCLILaunchPlan,
        scriptDirectory: URL? = nil,
        terminalAppURL: URL? = nil,
        terminalAppResolver: TerminalAppResolver? = nil,
        terminalOpener: (@MainActor (URL) async throws -> Void)? = nil
    ) async throws -> URL {
        let scriptURL = try await Task.detached(priority: .userInitiated) {
            try writeEphemeralCommandScript(for: plan, in: scriptDirectory)
        }.value
        if let terminalOpener {
            do {
                try await terminalOpener(scriptURL)
                return scriptURL
            } catch {
                try? FileManager.default.removeItem(at: scriptURL)
                throw error
            }
        }

        let resolver = terminalAppResolver ?? defaultTerminalAppResolver
        let resolvedTerminalURL: URL
        if let explicit = terminalAppURL, FileManager.default.fileExists(atPath: explicit.path) {
            resolvedTerminalURL = explicit
        } else if let resolved = resolver(plan.terminalPreference) {
            resolvedTerminalURL = resolved
        } else {
            try? FileManager.default.removeItem(at: scriptURL)
            if plan.terminalPreference == .systemDefault || plan.terminalPreference == .terminal {
                throw AgyCLILaunchError.terminalAppNotFound
            }
            throw AgyCLILaunchError.preferredTerminalNotFound(plan.terminalPreference)
        }

        do {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.open(
                [scriptURL],
                withApplicationAt: resolvedTerminalURL,
                configuration: configuration
            )
            return scriptURL
        } catch {
            try? FileManager.default.removeItem(at: scriptURL)
            throw AgyCLILaunchError.launchFailed(error.localizedDescription)
        }
    }

    public static func shellQuote(_ value: String) -> String {
        let safeScalars = value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_"
                || scalar == "-"
                || scalar == "="
                || scalar == "."
                || scalar == ":"
                || scalar == "/"
                || scalar == ","
                || scalar == "@"
                || scalar == "%"
                || scalar == "+"
        }
        if !value.isEmpty && safeScalars {
            return value
        }
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}

import AppKit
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
    case invalidExecutablePath(String)
    case terminalAppNotFound
    case scriptWriteFailed(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProxyConfiguration(let error):
            return "Invalid proxy configuration: \(error)"
        case .invalidExecutablePath(let path):
            return "Invalid agy CLI executable path: \(path)"
        case .terminalAppNotFound:
            return "macOS Terminal.app could not be located"
        case .scriptWriteFailed(let detail):
            return "Failed preparing Terminal launch script: \(detail)"
        case .launchFailed(let detail):
            return "Failed opening Terminal for agy: \(detail)"
        }
    }
}

/// Deterministic, shell-safe launch plan for running `agy` in an interactive terminal
/// (supporting first-run OAuth login and normal CLI sessions) under Himalaya's routing topology.
public struct AgyCLILaunchPlan: Sendable, Equatable {
    public let executablePath: String
    public let routeSummary: String
    public let environment: [String: String]
    public let unsetKeys: [String]
    /// Single-line POSIX `env` command safe to copy into zsh, bash, fish, iTerm2, Ghostty, or Warp.
    public let shellCommand: String
    /// Self-cleaning `#!/bin/zsh` wrapper script opened by macOS `Terminal.app`.
    public let terminalScriptContents: String

    public init(
        executablePath: String,
        routeSummary: String,
        environment: [String: String],
        unsetKeys: [String],
        shellCommand: String,
        terminalScriptContents: String
    ) {
        self.executablePath = executablePath
        self.routeSummary = routeSummary
        self.environment = environment
        self.unsetKeys = unsetKeys
        self.shellCommand = shellCommand
        self.terminalScriptContents = terminalScriptContents
    }
}

/// Builds topology-aware `agy` CLI launch plans and opens an interactive macOS Terminal session
/// via a self-cleaning `0700` `.command` script (zero AppleScript Automation prompts).
public enum AgyCLILauncher {
    public static let defaultTerminalAppURL = URL(
        fileURLWithPath: "/System/Applications/Utilities/Terminal.app",
        isDirectory: true
    )

    public static func buildLaunchPlan(
        executablePath: String,
        config: ProxyConfig
    ) throws -> AgyCLILaunchPlan {
        let trimmedExec = executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExec.isEmpty,
              !trimmedExec.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) else {
            throw AgyCLILaunchError.invalidExecutablePath(executablePath)
        }

        let params: (arguments: [String], environment: [String: String])
        do {
            params = try DirectOriginalEngine.buildLaunchParameters(config: config)
        } catch let engineError as DirectOriginalEngineError {
            if case .invalidProxyConfiguration(let validationError) = engineError {
                throw AgyCLILaunchError.invalidProxyConfiguration(validationError)
            }
            throw AgyCLILaunchError.launchFailed(engineError.localizedDescription)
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

        let sortedEnv = params.environment.sorted { lhs, rhs in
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

        let shellCommand = tokens.joined(separator: " ")

        let quotedBanner = shellQuote(routeSummary)
        let script = """
        #!/bin/zsh
        # Ephemeral Himalaya launcher for Antigravity CLI (agy). Self-deletes immediately before exec.
        rm -f -- "$0" 2>/dev/null || true
        printf '\\033[1mHimalaya · agy\\033[0m (%s)\\n' \(quotedBanner)
        printf 'First-run login opens Google OAuth automatically; use /logout inside agy to switch accounts.\\n\\n'
        exec \(shellCommand)
        """

        return AgyCLILaunchPlan(
            executablePath: trimmedExec,
            routeSummary: routeSummary,
            environment: params.environment,
            unsetKeys: unsetKeys,
            shellCommand: shellCommand,
            terminalScriptContents: script
        )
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

    /// Opens an interactive macOS `Terminal.app` window executing `plan`.
    /// Tests MUST inject `terminalOpener` and never launch the host `Terminal.app` or real `agy`.
    @MainActor
    @discardableResult
    public static func openInTerminal(
        plan: AgyCLILaunchPlan,
        scriptDirectory: URL? = nil,
        terminalAppURL: URL = defaultTerminalAppURL,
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

        let resolvedTerminalURL: URL
        if FileManager.default.fileExists(atPath: terminalAppURL.path) {
            resolvedTerminalURL = terminalAppURL
        } else if let discovered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            resolvedTerminalURL = discovered
        } else {
            try? FileManager.default.removeItem(at: scriptURL)
            throw AgyCLILaunchError.terminalAppNotFound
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

import AppKit
public import Foundation
public import HimalayaCore

public struct LaunchPlan: Sendable, Equatable, Hashable {
    public let executableURL: URL
    public let arguments: [String]
    public let environment: [String: String]

    public init(executableURL: URL, arguments: [String], environment: [String: String]) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
    }
}

public enum DirectOriginalEngineError: LocalizedError, Sendable, Equatable {
    case invalidProxyConfiguration(ProxyConfigValidationError)
    case invalidLaunchOverrides(AntigravityLaunchOverrideValidationError)
    case missingBundleExecutable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProxyConfiguration(let error):
            return "Invalid proxy configuration: \(error)"
        case .invalidLaunchOverrides(let error):
            return Self.describeOverrideError(error)
        case .missingBundleExecutable(let path):
            return "Missing executable in source app at \(path)"
        }
    }

    public static func describeOverrideError(_ error: AntigravityLaunchOverrideValidationError) -> String {
        switch error {
        case .protectedAppFlag(let flag):
            return "Protected proxy flag cannot be overridden: \(flag)"
        case .invalidAppArgument(let arg):
            return "Invalid custom App argument: \(arg)"
        case .protectedEnvironmentKey(let key):
            return "Protected proxy environment variable cannot be overridden: \(key)"
        case .invalidEnvironmentKey(let key):
            return "Invalid custom environment variable name: \(key)"
        case .invalidEnvironmentValue(let key):
            return "Invalid control characters in environment value for \(key)"
        case .invalidCustomAgyPath(let path):
            return "Invalid custom agy executable path: \(path)"
        case .invalidAgyArgument(let arg):
            return "Invalid custom agy argument: \(arg)"
        case .protectedNoProxyHost(let host):
            return "NO_PROXY must not bypass protected host or catch-all rule: \(host)"
        }
    }
}

/// Deterministic outcome of a bounded graceful-stop attempt for a single Himalaya-managed PID.
public enum GracefulStopOutcome: Sendable, Equatable, Hashable {
    case alreadyExited(pid: Int32)
    case terminated(pid: Int32)
    case timedOutStillRunning(pid: Int32)
    case requestRejected(pid: Int32)
    case invalidPID(Int32)

    public var didExit: Bool {
        switch self {
        case .alreadyExited, .terminated:
            return true
        case .timedOutStillRunning, .requestRejected, .invalidPID:
            return false
        }
    }
}

/// Safe, bounded graceful-stop controller for a Himalaya-launched App PID.
///
/// Hard Host Safety guarantees (`AGENTS.md`):
/// - Acts ONLY on the exact `managedPID` supplied by an explicit user Stop action.
/// - Requests graceful termination via `NSRunningApplication(processIdentifier: pid)?.terminate()`
///   behind an injectable closure so tests never signal real host processes.
/// - NEVER sends automatic `SIGKILL`, NEVER invokes `pkill` / `killall`, and NEVER touches
///   unmanaged external instances.
public struct ManagedAppStopper: Sendable {
    public typealias TerminateRequester = @Sendable (Int32) async -> Bool
    public typealias PIDAliveChecker = @Sendable (Int32) -> Bool

    public static let defaultTimeout: Duration = .seconds(5)
    public static let defaultPollInterval: Duration = .milliseconds(100)

    private let requestTerminate: TerminateRequester
    private let isPIDAlive: PIDAliveChecker

    public init(
        requestTerminate: @escaping TerminateRequester,
        isPIDAlive: @escaping PIDAliveChecker
    ) {
        self.requestTerminate = requestTerminate
        self.isPIDAlive = isPIDAlive
    }

    /// Production stopper backed by `NSRunningApplication.terminate()` and `kill(pid, 0)` liveness polling.
    public static func live() -> ManagedAppStopper {
        ManagedAppStopper(
            requestTerminate: { pid in
                await MainActor.run {
                    NSRunningApplication(processIdentifier: pid)?.terminate() ?? false
                }
            },
            isPIDAlive: OriginalAppConflictDetector.liveIsPIDAlive
        )
    }

    /// Requests graceful termination of `managedPID` and waits up to `timeout` for process exit.
    /// Cooperatively honors `Task.checkCancellation()` on every polling tick.
    public func stopGracefully(
        managedPID: Int32,
        timeout: Duration = ManagedAppStopper.defaultTimeout,
        pollInterval: Duration = ManagedAppStopper.defaultPollInterval
    ) async throws -> GracefulStopOutcome {
        try Task.checkCancellation()
        guard managedPID > 0 else {
            return .invalidPID(managedPID)
        }
        guard isPIDAlive(managedPID) else {
            return .alreadyExited(pid: managedPID)
        }

        let accepted = await requestTerminate(managedPID)
        try Task.checkCancellation()

        if !accepted {
            if !isPIDAlive(managedPID) {
                return .alreadyExited(pid: managedPID)
            }
            return .requestRejected(pid: managedPID)
        }

        let effectivePoll = pollInterval > .zero ? pollInterval : .milliseconds(25)
        let deadline = ContinuousClock.now.advanced(by: timeout > .zero ? timeout : .zero)

        while isPIDAlive(managedPID) {
            try Task.checkCancellation()
            if ContinuousClock.now >= deadline {
                return .timedOutStillRunning(pid: managedPID)
            }
            try await Task.sleep(for: effectivePoll)
        }

        return .terminated(pid: managedPID)
    }
}

/// Launches the original Antigravity.app directly with standard Chromium proxy flags and POSIX
/// proxy environment variables (zero copy, zero modification, zero re-signing).
public struct DirectOriginalEngine: Sendable {
    public init() {}

    /// All proxy-related environment keys managed by Himalaya for child processes.
    public static let managedProxyEnvironmentKeys: [String] = [
        "ALL_PROXY",
        "all_proxy",
        "HTTP_PROXY",
        "http_proxy",
        "HTTPS_PROXY",
        "https_proxy",
        "NO_PROXY",
        "no_proxy",
        "NODE_USE_ENV_PROXY"
    ]

    /// HTTP-only proxy environment keys that MUST NOT be injected when targeting a SOCKS5-only port.
    public static let httpOnlyProxyEnvironmentKeys: [String] = [
        "HTTP_PROXY",
        "http_proxy",
        "HTTPS_PROXY",
        "https_proxy",
        "NODE_USE_ENV_PROXY"
    ]

    /// Validates `config.noProxy` against protected Google/Antigravity hosts, wildcards,
    /// broad `.google` TLDs, and catch-all CIDRs (`0.0.0.0/0`, `::/0`).
    public static func firstProtectedNoProxyViolation(matcher: NoProxyMatcher) -> String? {
        if matcher.hasWildcardAll {
            return "*"
        }
        if let catchAllCIDR = matcher.firstCatchAllCIDRRule {
            return catchAllCIDR
        }
        if let disallowedWildcard = matcher.firstDisallowedWildcardRule {
            return disallowedWildcard
        }
        for rule in matcher.rules {
            let lower = rule.lowercased()
            if lower == "0.0.0.0/0" || lower == "::/0" || lower == "[::]/0" || lower == "*.google" || lower == ".google" || lower == "google" {
                return rule
            }
        }
        for host in AntigravityLaunchOverrides.protectedNoProxyHosts {
            if matcher.matches(host: host) || matcher.matches(host: "www.\(host)") {
                return host
            }
        }
        return nil
    }

    /// Builds the validated POSIX proxy environment + validated custom environment overrides
    /// without coupling CLI callers to App-only custom arguments.
    public static func buildProxyEnvironment(
        config: ProxyConfig
    ) throws -> [String: String] {
        try buildProxyEnvironmentAndMatcher(config: config).environment
    }

    private static func buildProxyEnvironmentAndMatcher(
        config: ProxyConfig
    ) throws -> (environment: [String: String], matcher: NoProxyMatcher?) {
        do {
            try config.validate()
        } catch {
            throw DirectOriginalEngineError.invalidProxyConfiguration(error)
        }

        let customEnv: [String: String]
        do {
            customEnv = try config.launchOverrides.validatedEnvironment()
        } catch {
            throw DirectOriginalEngineError.invalidLaunchOverrides(error)
        }

        if config.routingMode == .direct {
            return (customEnv, nil)
        }

        if config.noProxy.unicodeScalars.contains(where: {
            ($0.value < 0x20 && $0 != "\t")
                || $0.value == 0x7F
                || ($0.properties.isWhitespace && $0 != " " && $0 != "\t")
        }) {
            throw DirectOriginalEngineError.invalidLaunchOverrides(.invalidEnvironmentValue(key: "NO_PROXY"))
        }

        let matcher = NoProxyMatcher(raw: config.noProxy)
        if matcher.hasForbiddenControlScalars || matcher.firstMalformedRule != nil {
            throw DirectOriginalEngineError.invalidLaunchOverrides(.invalidEnvironmentValue(key: "NO_PROXY"))
        }
        if let violation = firstProtectedNoProxyViolation(matcher: matcher) {
            throw DirectOriginalEngineError.invalidLaunchOverrides(.protectedNoProxyHost(violation))
        }

        let host = config.formattedHostForURL
        let socksPort = config.effectiveSocksPort
        let httpPort = config.effectiveHttpPort
        let httpsPort = config.effectiveHttpsPort

        var env: [String: String] = customEnv
        env["ALL_PROXY"] = "socks5h://\(host):\(socksPort)"
        env["all_proxy"] = "socks5h://\(host):\(socksPort)"
        env["NO_PROXY"] = config.noProxy
        env["no_proxy"] = config.noProxy

        if config.supportsHTTPProxy {
            env["HTTP_PROXY"] = "http://\(host):\(httpPort)"
            env["http_proxy"] = "http://\(host):\(httpPort)"
            env["HTTPS_PROXY"] = "http://\(host):\(httpsPort)"
            env["https_proxy"] = "http://\(host):\(httpsPort)"
            env["NODE_USE_ENV_PROXY"] = "1"
        }

        return (env, matcher)
    }

    /// Builds the Chromium `--host-resolver-rules` value that fail-closes remote DNS via
    /// `MAP * ~NOTFOUND` while excluding `proxyHost` and every sanitized, bounded `noProxy` rule
    /// so bypassed LAN/loopback targets remain resolvable and reachable DIRECT.
    public static func buildHostResolverRules(proxyHost: String, noProxy: String) -> String {
        buildHostResolverRules(proxyHost: proxyHost, matcher: NoProxyMatcher(raw: noProxy))
    }

    public static func buildHostResolverRules(proxyHost: String, matcher: NoProxyMatcher) -> String {
        let excludes = matcher.hostResolverExcludePatterns(proxyHost: proxyHost)
        guard !excludes.isEmpty else {
            return "MAP * ~NOTFOUND"
        }
        return "MAP * ~NOTFOUND , " + excludes.map { "EXCLUDE \($0)" }.joined(separator: " , ")
    }

    /// Convenience overload building Chromium `--host-resolver-rules` from `config.normalizedHost` and `config.noProxy`.
    public static func buildHostResolverRules(for config: ProxyConfig) -> String {
        buildHostResolverRules(proxyHost: config.normalizedHost, noProxy: config.noProxy)
    }

    /// Fail-closed structural validator for a Chromium `--host-resolver-rules` value:
    /// - Must start with `MAP * ~NOTFOUND , EXCLUDE <normalizedProxyHost>`
    /// - Must contain ONLY `EXCLUDE <safePattern>` clauses after the leading `MAP * ~NOTFOUND`
    /// - Must NEVER contain `EXCLUDE *`, `EXCLUDE ?`, control/injection characters, smuggled directives,
    ///   or any pattern matching `AntigravityLaunchOverrides.protectedNoProxyHosts` (or `www.<host>`).
    public static func isValidHostResolverRules(_ rulesValue: String, proxyHost: String) -> Bool {
        guard !rulesValue.isEmpty,
              !rulesValue.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value >= 0x7F || $0 == ";" }),
              let expectedProxyToken = NoProxyMatcher.hostResolverExcludePatterns(proxyHost: proxyHost, noProxy: "").first
        else {
            return false
        }

        let requiredPrefix = "MAP * ~NOTFOUND , EXCLUDE \(expectedProxyToken)"
        guard rulesValue == requiredPrefix || rulesValue.hasPrefix(requiredPrefix + " , ") else {
            return false
        }

        let directives = rulesValue.split(separator: ",", omittingEmptySubsequences: false)
        guard directives.count >= 2,
              directives.count <= NoProxyMatcher.maxHostResolverExcludePatterns + 1
        else {
            return false
        }

        let firstDirective = directives[0].trimmingCharacters(in: .whitespaces)
        guard firstDirective == "MAP * ~NOTFOUND" else {
            return false
        }

        for directive in directives.dropFirst() {
            let trimmed = directive.trimmingCharacters(in: .whitespaces)
            let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard tokens.count == 2, tokens[0] == "EXCLUDE" else {
                return false
            }
            let pattern = String(tokens[1])
            guard !pattern.isEmpty,
                  pattern != "*",
                  pattern != "?",
                  !pattern.contains("?")
            else {
                return false
            }
            let allAllowedChars = pattern.unicodeScalars.allSatisfy { scalar in
                (scalar >= "a" && scalar <= "z")
                    || (scalar >= "0" && scalar <= "9")
                    || scalar == "."
                    || scalar == "-"
                    || scalar == "_"
                    || scalar == ":"
                    || scalar == "["
                    || scalar == "]"
                    || scalar == "*"
            }
            let hasAlphaNum = pattern.unicodeScalars.contains { scalar in
                (scalar >= "a" && scalar <= "z")
                    || (scalar >= "0" && scalar <= "9")
            }
            guard allAllowedChars, hasAlphaNum else {
                return false
            }
            for protectedHost in AntigravityLaunchOverrides.protectedNoProxyHosts {
                if NoProxyMatcher.matchesHostResolverPattern(pattern, host: protectedHost)
                    || NoProxyMatcher.matchesHostResolverPattern(pattern, host: "www.\(protectedHost)")
                {
                    return false
                }
            }
        }

        return true
    }

    /// Builds the deterministic Chromium command-line switches and POSIX proxy environment variables
    /// for `config`, respecting `.direct`, `.socks5Only`, `.mixed`, and `.split` topologies and
    /// applying validated `config.launchOverrides` while strictly rejecting protected flag/env/NO_PROXY overrides.
    public static func buildLaunchParameters(
        config: ProxyConfig
    ) throws -> (arguments: [String], environment: [String: String]) {
        let (env, prebuiltMatcher) = try buildProxyEnvironmentAndMatcher(config: config)

        let customAppArgs: [String]
        do {
            customAppArgs = try config.launchOverrides.validatedAppArguments()
        } catch {
            throw DirectOriginalEngineError.invalidLaunchOverrides(error)
        }

        if config.routingMode == .direct {
            var directArgs: [String] = []
            if config.blockUDP {
                directArgs.append("--disable-quic")
                directArgs.append("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
            }
            directArgs.append(contentsOf: customAppArgs)
            return (arguments: directArgs, environment: env)
        }

        let host = config.formattedHostForURL
        let socksPort = config.effectiveSocksPort
        let matcher = prebuiltMatcher ?? NoProxyMatcher(raw: config.noProxy)
        let bypass = matcher.rules.joined(separator: ";")
        let hostResolverRules = buildHostResolverRules(proxyHost: config.normalizedHost, matcher: matcher)

        var args = [
            "--proxy-server=socks5://\(host):\(socksPort)",
            "--proxy-bypass-list=\(bypass)",
            "--host-resolver-rules=\(hostResolverRules)"
        ]
        if config.blockUDP {
            args.append("--disable-quic")
            args.append("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
        }
        args.append(contentsOf: customAppArgs)

        return (arguments: args, environment: env)
    }

    /// Merges `launchEnvironment` onto `baseEnvironment`, stripping stale inherited proxy variables
    /// that would conflict with `.direct` or `.socks5Only` routing topologies.
    public static func applyEnvironment(
        _ launchEnvironment: [String: String],
        for config: ProxyConfig,
        to baseEnvironment: [String: String]
    ) -> [String: String] {
        var merged = baseEnvironment
        switch config.routingMode {
        case .direct:
            for key in managedProxyEnvironmentKeys {
                merged.removeValue(forKey: key)
            }
        case .externalProxy:
            if !config.supportsHTTPProxy {
                for key in httpOnlyProxyEnvironmentKeys {
                    merged.removeValue(forKey: key)
                }
            }
        }
        for (key, value) in launchEnvironment {
            merged[key] = value
        }
        return merged
    }

    public func prepareLaunchPlan(
        sourceAppURL: URL,
        config: ProxyConfig
    ) throws -> LaunchPlan {
        let params = try Self.buildLaunchParameters(config: config)
        guard let execURL = Bundle(url: sourceAppURL)?.executableURL else {
            throw DirectOriginalEngineError.missingBundleExecutable(sourceAppURL.path)
        }
        return LaunchPlan(
            executableURL: execURL.standardizedFileURL,
            arguments: params.arguments,
            environment: params.environment
        )
    }

    /// Convenience helper forwarding to `ManagedAppStopper` for safe graceful stop of a tracked App PID.
    public static func stopManagedAppGracefully(
        managedPID: Int32,
        stopper: ManagedAppStopper = .live(),
        timeout: Duration = ManagedAppStopper.defaultTimeout,
        pollInterval: Duration = ManagedAppStopper.defaultPollInterval
    ) async throws -> GracefulStopOutcome {
        try await stopper.stopGracefully(
            managedPID: managedPID,
            timeout: timeout,
            pollInterval: pollInterval
        )
    }
}

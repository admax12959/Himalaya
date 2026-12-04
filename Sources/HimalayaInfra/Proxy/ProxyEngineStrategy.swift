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
    case missingBundleExecutable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProxyConfiguration(let error):
            return "Invalid proxy configuration: \(error)"
        case .missingBundleExecutable(let path):
            return "Missing executable in source app at \(path)"
        }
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

    /// Builds the deterministic Chromium command-line switches and POSIX proxy environment variables
    /// for `config`, respecting `.direct`, `.socks5Only`, `.mixed`, and `.split` topologies.
    public static func buildLaunchParameters(
        config: ProxyConfig
    ) throws -> (arguments: [String], environment: [String: String]) {
        do {
            try config.validate()
        } catch {
            throw DirectOriginalEngineError.invalidProxyConfiguration(error)
        }

        if config.routingMode == .direct {
            var directArgs: [String] = []
            if config.blockUDP {
                directArgs.append("--disable-quic")
                directArgs.append("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
            }
            return (arguments: directArgs, environment: [:])
        }

        let host = config.formattedHostForURL
        let resolverExcludeHost = config.normalizedHost
        let socksPort = config.effectiveSocksPort
        let httpPort = config.effectiveHttpPort
        let httpsPort = config.effectiveHttpsPort
        let bypass = NoProxyMatcher(raw: config.noProxy).rules.joined(separator: ";")

        var args = [
            "--proxy-server=socks5://\(host):\(socksPort)",
            "--proxy-bypass-list=\(bypass)",
            "--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE \(resolverExcludeHost)"
        ]
        if config.blockUDP {
            args.append("--disable-quic")
            args.append("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
        }

        var env: [String: String] = [
            "ALL_PROXY": "socks5h://\(host):\(socksPort)",
            "all_proxy": "socks5h://\(host):\(socksPort)",
            "NO_PROXY": config.noProxy,
            "no_proxy": config.noProxy
        ]
        if config.supportsHTTPProxy {
            env["HTTP_PROXY"] = "http://\(host):\(httpPort)"
            env["http_proxy"] = "http://\(host):\(httpPort)"
            env["HTTPS_PROXY"] = "http://\(host):\(httpsPort)"
            env["https_proxy"] = "http://\(host):\(httpsPort)"
            env["NODE_USE_ENV_PROXY"] = "1"
        }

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
}

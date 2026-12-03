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

    /// Builds the deterministic Chromium command-line switches and 8 standard POSIX proxy
    /// environment variables for `config`, escaping IPv6 hosts in URL brackets.
    public static func buildLaunchParameters(
        config: ProxyConfig
    ) throws -> (arguments: [String], environment: [String: String]) {
        do {
            try config.validate()
        } catch {
            throw DirectOriginalEngineError.invalidProxyConfiguration(error)
        }

        let host = config.formattedHostForURL
        let socksPort = config.effectiveSocksPort
        let httpPort = config.effectiveHttpPort
        let httpsPort = config.effectiveHttpsPort
        let bypass = NoProxyMatcher(raw: config.noProxy).rules.joined(separator: ";")

        var args = [
            "--proxy-server=socks5://\(host):\(socksPort)",
            "--proxy-bypass-list=\(bypass)"
        ]
        if config.blockUDP {
            args.append("--disable-quic")
            args.append("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
        }

        let env: [String: String] = [
            "ALL_PROXY": "socks5h://\(host):\(socksPort)",
            "all_proxy": "socks5h://\(host):\(socksPort)",
            "HTTP_PROXY": "http://\(host):\(httpPort)",
            "http_proxy": "http://\(host):\(httpPort)",
            "HTTPS_PROXY": "http://\(host):\(httpsPort)",
            "https_proxy": "http://\(host):\(httpsPort)",
            "NO_PROXY": config.noProxy,
            "no_proxy": config.noProxy,
            "NODE_USE_ENV_PROXY": "1"
        ]

        return (arguments: args, environment: env)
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

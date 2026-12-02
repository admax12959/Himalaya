public import Foundation
public import HimalayaCore

public struct LaunchPlan: Sendable, Equatable {
    public let executableURL: URL
    public let arguments: [String]
    public let environment: [String: String]

    public init(executableURL: URL, arguments: [String], environment: [String: String]) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
    }
}

public protocol ProxyEngineStrategy: Sendable {
    var mode: AntigravityEngineMode { get }
    func prepareLaunchPlan(
        sourceAppURL: URL,
        runtimeAppURL: URL,
        config: ProxyConfig,
        paths: AppSupportPaths
    ) throws -> LaunchPlan
}

/// Strategy A: Launches the isolated ad-hoc re-signed runtime copy (whose main executable is HimalayaGateLauncher).
public struct IsolatedCopyEngine: ProxyEngineStrategy {
    public let mode: AntigravityEngineMode = .isolatedCopy

    public init() {}

    public func prepareLaunchPlan(
        sourceAppURL: URL,
        runtimeAppURL: URL,
        config: ProxyConfig,
        paths: AppSupportPaths
    ) throws -> LaunchPlan {
        // Hot-update external proxy.env without touching the signed runtime bundle
        let telemetryToken = InterposeTelemetryTokenStore.loadOrCreateFailOpen(at: paths.telemetryTokenURL)
        let telemetrySocketPath = telemetryToken != nil ? paths.interposeTelemetrySocketURL.path : nil
        let telemetryTokenHex = telemetryToken.map(ProxyEnvCodec.formatTelemetryToken)
        let envContent = ProxyEnvCodec.encode(
            config: config,
            telemetrySocketPath: telemetrySocketPath,
            telemetryTokenHex: telemetryTokenHex
        )
        try AtomicFileStore.writeAtomically(Data(envContent.utf8), to: paths.proxyEnvURL, permissions: 0o600)

        let bundle = Bundle(url: runtimeAppURL)
        guard let execURL = bundle?.executableURL else {
            throw NSError(
                domain: "Himalaya.IsolatedCopyEngine",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing executable in runtime copy at \(runtimeAppURL.path)"]
            )
        }

        return LaunchPlan(
            executableURL: execURL.standardizedFileURL,
            arguments: [],
            environment: [
                "HIMALAYA_ENV_FILE": paths.proxyEnvURL.path
            ]
        )
    }
}

/// Strategy B: Launches the original app directly with Chromium proxy flags & env vars (zero modification to app bundle).
public struct DirectOriginalEngine: ProxyEngineStrategy {
    public let mode: AntigravityEngineMode = .directOriginal

    public init() {}

    public func prepareLaunchPlan(
        sourceAppURL: URL,
        runtimeAppURL: URL,
        config: ProxyConfig,
        paths: AppSupportPaths
    ) throws -> LaunchPlan {
        guard let execURL = Bundle(url: sourceAppURL)?.executableURL else {
            throw NSError(
                domain: "Himalaya.DirectOriginalEngine",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing executable in source app at \(sourceAppURL.path)"]
            )
        }

        let host = config.formattedHostForURL
        let socksPort = config.effectiveSocksPort
        let httpPort = config.effectiveHttpPort
        let httpsPort = config.effectiveHttpsPort
        let bypass = config.noProxy
            .replacingOccurrences(of: ",", with: ";")
            .replacingOccurrences(of: " ", with: "")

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
            "no_proxy": config.noProxy
        ]

        return LaunchPlan(executableURL: execURL, arguments: args, environment: env)
    }
}

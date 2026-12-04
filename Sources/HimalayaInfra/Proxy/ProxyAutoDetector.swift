import Foundation
public import HimalayaCore

public struct DetectedProxyCandidate: Sendable, Equatable, Identifiable {
    public var id: String { "\(preset.rawValue)-\(host)-\(socksPort)-\(httpPort)" }
    public let preset: ProxyPreset
    public let host: String
    public let portMode: ProxyPortMode
    public let socksPort: Int
    public let httpPort: Int
    public let httpsPort: Int
    public let latencyMs: Int

    public init(
        preset: ProxyPreset,
        host: String = "127.0.0.1",
        portMode: ProxyPortMode,
        socksPort: Int,
        httpPort: Int,
        httpsPort: Int,
        latencyMs: Int
    ) {
        self.preset = preset
        self.host = host
        self.portMode = portMode
        self.socksPort = socksPort
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.latencyMs = latencyMs
    }
}

public enum ProxyAutoDetector {
    public struct ProbeSpec: Sendable, Equatable {
        public let preset: ProxyPreset
        public let host: String
        public let portMode: ProxyPortMode
        public let socksPort: Int
        public let httpPort: Int
        public let httpsPort: Int

        public init(
            preset: ProxyPreset,
            host: String = "127.0.0.1",
            portMode: ProxyPortMode,
            socksPort: Int,
            httpPort: Int,
            httpsPort: Int
        ) {
            self.preset = preset
            self.host = host
            self.portMode = portMode
            self.socksPort = socksPort
            self.httpPort = httpPort
            self.httpsPort = httpsPort
        }
    }

    /// Default probe specs for independent external local proxy clients (including external sing-box).
    public static let defaultSpecs: [ProbeSpec] = [
        ProbeSpec(preset: .clashVerge, portMode: .mixed, socksPort: 7897, httpPort: 7897, httpsPort: 7897),
        ProbeSpec(preset: .mihomo, portMode: .mixed, socksPort: 7890, httpPort: 7890, httpsPort: 7890),
        ProbeSpec(preset: .surge, portMode: .split, socksPort: 6153, httpPort: 6152, httpsPort: 6152),
        ProbeSpec(preset: .singBox, portMode: .mixed, socksPort: 2081, httpPort: 2081, httpsPort: 2081),
        ProbeSpec(preset: .v2ray, portMode: .split, socksPort: 10808, httpPort: 10809, httpsPort: 10809)
    ]

    /// Concurrently scans candidate local proxy ports in <350ms.
    public static func scan(
        specs: [ProbeSpec] = defaultSpecs,
        timeoutMs: Int = 250
    ) async -> [DetectedProxyCandidate] {
        await withTaskGroup(of: DetectedProxyCandidate?.self) { group in
            for spec in specs {
                group.addTask {
                    let outcome = await ProxyHealthProbe.probeSocks5(
                        host: spec.host,
                        port: spec.socksPort,
                        timeoutMs: timeoutMs
                    )
                    guard case .reachable(let latency) = outcome else {
                        return nil
                    }
                    if spec.portMode == .split {
                        let httpOK = await ProxyHealthProbe.probeHTTPProxy(
                            host: spec.host,
                            port: spec.httpPort,
                            timeoutMs: timeoutMs
                        )
                        let httpsOK = spec.httpsPort == spec.httpPort
                            ? httpOK
                            : await ProxyHealthProbe.probeHTTPProxy(
                                host: spec.host,
                                port: spec.httpsPort,
                                timeoutMs: timeoutMs
                            )
                        if httpOK && httpsOK {
                            return DetectedProxyCandidate(
                                preset: spec.preset,
                                host: spec.host,
                                portMode: .split,
                                socksPort: spec.socksPort,
                                httpPort: spec.httpPort,
                                httpsPort: spec.httpsPort,
                                latencyMs: latency
                            )
                        }
                        let socksPortSpeaksHTTP = await ProxyHealthProbe.probeHTTPProxy(
                            host: spec.host,
                            port: spec.socksPort,
                            timeoutMs: timeoutMs
                        )
                        return DetectedProxyCandidate(
                            preset: spec.preset,
                            host: spec.host,
                            portMode: socksPortSpeaksHTTP ? .mixed : .socks5Only,
                            socksPort: spec.socksPort,
                            httpPort: spec.socksPort,
                            httpsPort: spec.socksPort,
                            latencyMs: latency
                        )
                    }
                    let mixedSpeaksHTTP = await ProxyHealthProbe.probeHTTPProxy(
                        host: spec.host,
                        port: spec.socksPort,
                        timeoutMs: timeoutMs
                    )
                    return DetectedProxyCandidate(
                        preset: spec.preset,
                        host: spec.host,
                        portMode: mixedSpeaksHTTP ? .mixed : .socks5Only,
                        socksPort: spec.socksPort,
                        httpPort: spec.httpPort,
                        httpsPort: spec.httpsPort,
                        latencyMs: latency
                    )
                }
            }

            var found: [DetectedProxyCandidate] = []
            for await item in group {
                if let item {
                    found.append(item)
                }
            }
            let sorted = found.sorted { $0.socksPort < $1.socksPort }
            if sorted.isEmpty {
                AppLogCenter.shared.debug(
                    category: .proxy,
                    source: "ProxyAutoDetector",
                    "Scanned \(specs.count) local proxy preset(s): no active SOCKS5 endpoint detected"
                )
            } else {
                let summary = sorted.map { "\($0.preset.rawValue)@\($0.host):\($0.socksPort)(\($0.latencyMs)ms)" }.joined(separator: ", ")
                AppLogCenter.shared.info(
                    category: .proxy,
                    source: "ProxyAutoDetector",
                    "Scanned \(specs.count) local proxy preset(s): detected \(sorted.count) candidate(s) [\(summary)]"
                )
            }
            return sorted
        }
    }
}

public import Foundation
public import HimalayaCore
import CFNetwork

public struct SystemProxySnapshot: Sendable, Equatable {
    public let host: String
    public let portMode: ProxyPortMode
    public let socksPort: Int?
    public let httpPort: Int?
    public let httpsPort: Int?

    public init(
        host: String,
        portMode: ProxyPortMode,
        socksPort: Int?,
        httpPort: Int?,
        httpsPort: Int?
    ) {
        self.host = host
        self.portMode = portMode
        self.socksPort = socksPort
        self.httpPort = httpPort
        self.httpsPort = httpsPort
    }

    public var isHTTPOnly: Bool {
        socksPort == nil && (httpPort != nil || httpsPort != nil)
    }
}

public enum SystemProxyReader {
    public static func readCurrent() -> SystemProxySnapshot? {
        guard let unmanaged = CFNetworkCopySystemProxySettings() else {
            return nil
        }
        let dict = unmanaged.takeRetainedValue() as NSDictionary
        return parse(settings: dict)
    }

    public static func parse(settings: NSDictionary) -> SystemProxySnapshot? {
        let socksEnabled = (settings[kCFNetworkProxiesSOCKSEnable as String] as? NSNumber)?.intValue == 1
        let httpEnabled = (settings[kCFNetworkProxiesHTTPEnable as String] as? NSNumber)?.intValue == 1
        let httpsEnabled = (settings[kCFNetworkProxiesHTTPSEnable as String] as? NSNumber)?.intValue == 1

        let socksHost = socksEnabled ? (settings[kCFNetworkProxiesSOCKSProxy as String] as? String) : nil
        let socksPort = socksEnabled ? (settings[kCFNetworkProxiesSOCKSPort as String] as? NSNumber)?.intValue : nil

        let httpHost = httpEnabled ? (settings[kCFNetworkProxiesHTTPProxy as String] as? String) : nil
        let httpPort = httpEnabled ? (settings[kCFNetworkProxiesHTTPPort as String] as? NSNumber)?.intValue : nil

        let httpsHost = httpsEnabled ? (settings[kCFNetworkProxiesHTTPSProxy as String] as? String) : nil
        let httpsPort = httpsEnabled ? (settings[kCFNetworkProxiesHTTPSPort as String] as? NSNumber)?.intValue : nil

        let validSocks = socksPort.flatMap { (1...65535).contains($0) ? $0 : nil }
        let validHTTP = httpPort.flatMap { (1...65535).contains($0) ? $0 : nil }
        let validHTTPS = httpsPort.flatMap { (1...65535).contains($0) ? $0 : nil }

        guard validSocks != nil || validHTTP != nil || validHTTPS != nil else {
            return nil
        }

        let host = socksHost ?? httpHost ?? httpsHost ?? "127.0.0.1"

        if let s = validSocks {
            let h = validHTTP ?? s
            let hs = validHTTPS ?? h
            let mode: ProxyPortMode = (s == h && s == hs) ? .mixed : .split
            return SystemProxySnapshot(
                host: host,
                portMode: mode,
                socksPort: s,
                httpPort: h,
                httpsPort: hs
            )
        } else {
            let h = validHTTP ?? validHTTPS
            let hs = validHTTPS ?? validHTTP
            return SystemProxySnapshot(
                host: host,
                portMode: h == hs ? .mixed : .split,
                socksPort: nil,
                httpPort: h,
                httpsPort: hs
            )
        }
    }
}

import Foundation
import Darwin

public struct NoProxyMatcher: Sendable, Equatable {
    public let rules: [String]

    public init(raw: String) {
        self.rules = raw
            .split { $0 == "," || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public func matches(host: String) -> Bool {
        var normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") && normalized.count > 2 {
            normalized = String(normalized.dropFirst().dropLast())
        }
        if normalized.hasSuffix(".") && normalized.count > 1 {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return false }

        if normalized == "localhost" {
            return true
        }

        let directV4 = Self.parseIPv4(normalized)
        let targetV6 = directV4 == nil ? Self.parseIPv6(normalized) : nil
        let targetV4 = directV4 ?? targetV6.flatMap(Self.unwrapIPv4MappedIPv6)

        for rule in rules {
            if rule == "*" {
                return true
            }
            if let v4 = targetV4, Self.matchIPv4Rule(rule, ip: v4) {
                return true
            }
            if let v6 = targetV6, Self.matchIPv6Rule(rule, ip: v6) {
                return true
            }
            if targetV4 == nil && targetV6 == nil {
                if Self.matchHostnameRule(rule, host: normalized) {
                    return true
                }
            }
        }
        return false
    }

    private static func matchHostnameRule(_ rule: String, host: String) -> Bool {
        var pat = rule.lowercased()
        // Strip optional :port for plain hostname rules
        if !pat.hasPrefix("[") && !pat.contains("/") {
            if let colon = pat.firstIndex(of: ":"), pat.lastIndex(of: ":") == colon {
                pat = String(pat[..<colon])
            }
        }
        if pat.hasPrefix("*") {
            pat = String(pat.dropFirst())
        }
        if pat.hasPrefix(".") {
            pat = String(pat.dropFirst())
        }
        if pat.hasSuffix(".") && pat.count > 1 {
            pat.removeLast()
        }
        guard !pat.isEmpty else { return false }
        if host == pat {
            return true
        }
        return host.hasSuffix("." + pat)
    }

    public static func parseIPv4(_ s: String) -> UInt32? {
        var addr = in_addr()
        guard s.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else {
            return nil
        }
        return UInt32(bigEndian: addr.s_addr)
    }

    public static func parseIPv6(_ s: String) -> [UInt8]? {
        var addr = in6_addr()
        guard s.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    /// Extracts the embedded IPv4 address from an RFC 4291 IPv4-mapped IPv6 address (`::ffff:0:0/96`).
    public static func unwrapIPv4MappedIPv6(_ bytes: [UInt8]) -> UInt32? {
        guard bytes.count == 16 else { return nil }
        for i in 0..<10 {
            if bytes[i] != 0 { return nil }
        }
        guard bytes[10] == 0xFF, bytes[11] == 0xFF else { return nil }
        return (UInt32(bytes[12]) << 24)
            | (UInt32(bytes[13]) << 16)
            | (UInt32(bytes[14]) << 8)
            | UInt32(bytes[15])
    }

    private static func matchIPv4Rule(_ rule: String, ip: UInt32) -> Bool {
        let parts = rule.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let ipPart = String(parts[0])
        guard let net = parseIPv4(ipPart) else { return false }
        let prefix: Int
        if parts.count == 2 {
            guard let p = Int(parts[1]), (0...32).contains(p) else { return false }
            prefix = p
        } else {
            prefix = 32
        }
        if prefix == 0 { return true }
        let mask = UInt32.max << UInt32(32 - prefix)
        return (ip & mask) == (net & mask)
    }

    private static func matchIPv6Rule(_ rule: String, ip: [UInt8]) -> Bool {
        var ipPart: String
        var prefixStr: String?
        if rule.hasPrefix("[") {
            guard let closeIdx = rule.firstIndex(of: "]") else { return false }
            ipPart = String(rule[rule.index(after: rule.startIndex)..<closeIdx])
            let after = rule[rule.index(after: closeIdx)...]
            if after.hasPrefix("/") {
                prefixStr = String(after.dropFirst())
            } else if !after.isEmpty {
                return false
            }
        } else if let slashIdx = rule.firstIndex(of: "/") {
            ipPart = String(rule[..<slashIdx])
            prefixStr = String(rule[rule.index(after: slashIdx)...])
        } else {
            ipPart = rule
        }

        guard let net = parseIPv6(ipPart), net.count == 16, ip.count == 16 else { return false }
        let prefix: Int
        if let prefixStr {
            guard let p = Int(prefixStr), (0...128).contains(p) else { return false }
            prefix = p
        } else {
            prefix = 128
        }

        let fullBytes = prefix / 8
        let remBits = prefix % 8
        for i in 0..<fullBytes {
            if ip[i] != net[i] { return false }
        }
        if remBits > 0 {
            let mask = UInt8(0xFF) << UInt8(8 - remBits)
            if (ip[fullBytes] & mask) != (net[fullBytes] & mask) { return false }
        }
        return true
    }
}

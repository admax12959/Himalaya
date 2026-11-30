import Foundation

/// Deterministic 198.18.0.0/15 FakeIP bidirectional mapping table.
public struct FakeIPTable: Sendable, Equatable {
    public static let baseIPv4: UInt32 = 0xC612_0000 // 198.18.0.0
    public static let maskIPv4: UInt32 = 0xFFFE_0000 // /15
    public static let maxCapacity: Int = 65_534

    public let capacity: Int
    private var hostToIP: [String: UInt32] = [:]
    private var ipToHost: [UInt32: String] = [:]
    private var nextOffset: UInt32 = 1

    public init(capacity: Int = 4096) {
        self.capacity = max(1, min(capacity, Self.maxCapacity))
    }

    public static func isFakeIP(_ ip: UInt32) -> Bool {
        (ip & maskIPv4) == baseIPv4
    }

    public static func formatIPv4(_ ip: UInt32) -> String {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        let c = (ip >> 8) & 0xFF
        let d = ip & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    public var count: Int {
        ipToHost.count
    }

    @discardableResult
    public mutating func allocate(for rawHost: String) -> UInt32 {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let existing = hostToIP[host] {
            return existing
        }

        let offset = ((nextOffset - 1) % UInt32(capacity)) + 1
        let ip = Self.baseIPv4 + offset
        nextOffset = (offset % UInt32(capacity)) + 1

        if let evictedHost = ipToHost[ip] {
            hostToIP.removeValue(forKey: evictedHost)
        }
        ipToHost[ip] = host
        hostToIP[host] = ip
        return ip
    }

    public func lookupHost(for ip: UInt32) -> String? {
        guard Self.isFakeIP(ip) else { return nil }
        return ipToHost[ip]
    }

    public func lookupIP(for rawHost: String) -> UInt32? {
        hostToIP[rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }
}

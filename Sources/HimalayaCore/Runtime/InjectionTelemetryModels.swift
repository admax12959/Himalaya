public import Foundation

public enum InjectionTelemetryKind: UInt8, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case tcpProxy = 1
    case tcpDirect = 2
    case tcpError = 3
    case dnsFakeIP = 4
    case dnsDirect = 5
    case dnsBlockedV6 = 6
    case dnsError = 7
    case udpBlocked = 8
    case execPreserved = 9
    case execStripped = 10

    public var isError: Bool {
        switch self {
        case .tcpError, .dnsError:
            return true
        case .tcpProxy, .tcpDirect, .dnsFakeIP, .dnsDirect, .dnsBlockedV6, .udpBlocked, .execPreserved, .execStripped:
            return false
        }
    }

    public var isDNS: Bool {
        switch self {
        case .dnsFakeIP, .dnsDirect, .dnsBlockedV6, .dnsError:
            return true
        case .tcpProxy, .tcpDirect, .tcpError, .udpBlocked, .execPreserved, .execStripped:
            return false
        }
    }

    public var shortTag: String {
        switch self {
        case .tcpProxy: return "TCP"
        case .tcpDirect: return "DIR"
        case .tcpError: return "ERR"
        case .dnsFakeIP: return "DNS"
        case .dnsDirect: return "DNS"
        case .dnsBlockedV6: return "V6"
        case .dnsError: return "ERR"
        case .udpBlocked: return "UDP"
        case .execPreserved: return "EXEC"
        case .execStripped: return "STRIP"
        }
    }

    public var filterCategory: InjectionTelemetryFilterCategory {
        switch self {
        case .tcpProxy, .tcpDirect:
            return .tcp
        case .tcpError, .dnsError:
            return .errors
        case .dnsFakeIP, .dnsDirect, .dnsBlockedV6:
            return .dns
        case .udpBlocked:
            return .udpBlocked
        case .execPreserved, .execStripped:
            return .exec
        }
    }
}

public enum InjectionTelemetryPhase: UInt8, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case none = 0
    case proxyResolve = 1
    case proxyTcpConnect = 2
    case socks5Handshake = 3
    case fdSwap = 4
    case fakeIPWrap = 5
    case synthExhausted = 6
    case udpDns53 = 7
    case udpQuic = 8
    case udpOther = 9
    case noProxy = 10
}

public enum InjectionTelemetryFilterCategory: String, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case all
    case tcp
    case dns
    case udpBlocked
    case exec
    case errors

    public var id: String { rawValue }
}

public enum InjectionDiagnosisKey: Equatable, Hashable, Sendable {
    case proxyResolveFailed
    case proxyConnectionRefused
    case proxyConnectionTimedOut
    case socks5HandshakeFailed
    case socks5HandshakeTimedOut
    case fdSwapFailed
    case synthSlotsExhausted
    case fakeIPRingWrapped
    case dnsInvalidHost
    case dnsIPv6Blocked
    case udpDns53Blocked
    case udpQuicBlocked
    case udpOtherBlocked
    case tcpNoProxyDirect
    case dnsNoProxyDirect
    case tcpProxiedOK
    case dnsFakeIPAllocated
    case execPreservedInBundle
    case execStrippedOutOfBundle
    case genericError
}

public struct InjectionTelemetryEvent: Identifiable, Sendable, Equatable, Hashable {
    public let id: UInt64
    public let timestamp: Date
    public let kind: InjectionTelemetryKind
    public let phase: InjectionTelemetryPhase
    public let isConnectX: Bool
    public let hasFakeIP: Bool
    public let pid: Int32
    public let errNo: Int32
    public let latencyMs: UInt32
    public let suppressedCount: UInt32
    public let fakeIPv4: UInt32
    public let port: UInt16
    public let processName: String
    public let target: String
    public let detail: String

    public init(
        id: UInt64,
        timestamp: Date,
        kind: InjectionTelemetryKind,
        phase: InjectionTelemetryPhase,
        isConnectX: Bool = false,
        hasFakeIP: Bool = false,
        pid: Int32,
        errNo: Int32 = 0,
        latencyMs: UInt32 = 0,
        suppressedCount: UInt32 = 0,
        fakeIPv4: UInt32 = 0,
        port: UInt16 = 0,
        processName: String,
        target: String,
        detail: String = ""
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.phase = phase
        self.isConnectX = isConnectX
        self.hasFakeIP = hasFakeIP
        self.pid = pid
        self.errNo = errNo
        self.latencyMs = latencyMs
        self.suppressedCount = suppressedCount
        self.fakeIPv4 = fakeIPv4
        self.port = port
        self.processName = processName
        self.target = target
        self.detail = detail
    }

    public var isError: Bool {
        kind.isError
    }

    public var formattedFakeIP: String? {
        guard hasFakeIP && fakeIPv4 != 0 else { return nil }
        let a = (fakeIPv4 >> 24) & 0xFF
        let b = (fakeIPv4 >> 16) & 0xFF
        let c = (fakeIPv4 >> 8) & 0xFF
        let d = fakeIPv4 & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    public var displayTarget: String {
        if port > 0 && !target.isEmpty {
            if target.contains(":") && !target.hasPrefix("[") {
                return "[\(target)]:\(port)"
            }
            return "\(target):\(port)"
        }
        return target.isEmpty ? "-" : target
    }

    public var syscallLabel: String {
        switch kind {
        case .tcpProxy, .tcpDirect, .tcpError:
            return isConnectX ? "connectx" : "connect"
        case .dnsFakeIP, .dnsDirect, .dnsBlockedV6, .dnsError:
            return "getaddrinfo"
        case .udpBlocked:
            return isConnectX ? "connectx(UDP)" : "udp_send"
        case .execPreserved, .execStripped:
            return "spawn/exec"
        }
    }

    public var diagnosisKey: InjectionDiagnosisKey {
        switch (kind, phase) {
        case (.tcpError, .proxyResolve):
            return .proxyResolveFailed
        case (.tcpError, .proxyTcpConnect):
            return errNo == ETIMEDOUT ? .proxyConnectionTimedOut : .proxyConnectionRefused
        case (.tcpError, .socks5Handshake):
            return errNo == ETIMEDOUT ? .socks5HandshakeTimedOut : .socks5HandshakeFailed
        case (.tcpError, .fdSwap):
            return .fdSwapFailed
        case (.tcpError, _):
            return .genericError
        case (.dnsError, .synthExhausted):
            return .synthSlotsExhausted
        case (.dnsError, _):
            return .dnsInvalidHost
        case (.dnsFakeIP, .fakeIPWrap):
            return .fakeIPRingWrapped
        case (.dnsFakeIP, _):
            return .dnsFakeIPAllocated
        case (.dnsDirect, _):
            return .dnsNoProxyDirect
        case (.dnsBlockedV6, _):
            return .dnsIPv6Blocked
        case (.udpBlocked, .udpDns53):
            return .udpDns53Blocked
        case (.udpBlocked, .udpQuic):
            return .udpQuicBlocked
        case (.udpBlocked, _):
            return .udpOtherBlocked
        case (.tcpDirect, _):
            return .tcpNoProxyDirect
        case (.tcpProxy, _):
            return .tcpProxiedOK
        case (.execPreserved, _):
            return .execPreservedInBundle
        case (.execStripped, _):
            return .execStrippedOutOfBundle
        }
    }

    public func matches(category: InjectionTelemetryFilterCategory, query: String) -> Bool {
        matches(category: category, trimmedQuery: query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Fast filter accepting a pre-trimmed query string so callers avoid redundant trimming across 2,000-item scans.
    public func matches(category: InjectionTelemetryFilterCategory, trimmedQuery: String) -> Bool {
        switch category {
        case .all:
            break
        case .tcp:
            guard kind == .tcpProxy || kind == .tcpDirect || kind == .tcpError else { return false }
        case .dns:
            guard kind.isDNS else { return false }
        case .udpBlocked:
            guard kind == .udpBlocked else { return false }
        case .exec:
            guard kind == .execPreserved || kind == .execStripped else { return false }
        case .errors:
            guard isError || errNo != 0 else { return false }
        }

        guard !trimmedQuery.isEmpty else { return true }
        if target.localizedCaseInsensitiveContains(trimmedQuery) { return true }
        if processName.localizedCaseInsensitiveContains(trimmedQuery) { return true }
        if !detail.isEmpty && detail.localizedCaseInsensitiveContains(trimmedQuery) { return true }
        if syscallLabel.localizedCaseInsensitiveContains(trimmedQuery) { return true }
        if kind.shortTag.localizedCaseInsensitiveContains(trimmedQuery) { return true }
        if port > 0 && displayTarget.localizedCaseInsensitiveContains(trimmedQuery) { return true }
        if let fake = formattedFakeIP, fake.localizedCaseInsensitiveContains(trimmedQuery) { return true }
        if String(pid).contains(trimmedQuery) { return true }
        if errNo != 0 && String(errNo).contains(trimmedQuery) { return true }
        return false
    }
}

public struct InjectionTelemetryStats: Sendable, Equatable, Hashable {
    public var totalEvents: UInt64 = 0
    public var proxiedCount: UInt64 = 0
    public var directCount: UInt64 = 0
    public var dnsCount: UInt64 = 0
    public var udpBlockedCount: UInt64 = 0
    public var execPreservedCount: UInt64 = 0
    public var execStrippedCount: UInt64 = 0
    public var errorCount: UInt64 = 0
    public var suppressedCount: UInt64 = 0

    public init() {}
}

public struct InjectionEventBuffer: Sendable, Equatable {
    public let capacity: Int
    public private(set) var stats: InjectionTelemetryStats = InjectionTelemetryStats()
    public private(set) var evictedCount: UInt64 = 0

    private var storage: [InjectionTelemetryEvent?]
    private var head: Int = 0
    private var countStorage: Int = 0
    private var nextSequenceID: UInt64 = 1

    public init(capacity: Int = 2000) {
        let clamped = max(1, capacity)
        self.capacity = clamped
        self.storage = Array(repeating: nil, count: clamped)
    }

    public var count: Int { countStorage }
    public var isEmpty: Bool { countStorage == 0 }

    /// Returns stored entries ordered newest-first for live stream display.
    public var entriesNewestFirst: [InjectionTelemetryEvent] {
        guard countStorage > 0 else { return [] }
        var result: [InjectionTelemetryEvent] = []
        result.reserveCapacity(countStorage)
        for offset in stride(from: countStorage - 1, through: 0, by: -1) {
            let idx = (head + offset) % capacity
            if let entry = storage[idx] {
                result.append(entry)
            }
        }
        return result
    }

    @discardableResult
    public mutating func append(_ event: InjectionTelemetryEvent) -> InjectionTelemetryEvent {
        let seqID = max(nextSequenceID, event.id == 0 ? nextSequenceID : event.id)
        let stored = InjectionTelemetryEvent(
            id: seqID,
            timestamp: event.timestamp,
            kind: event.kind,
            phase: event.phase,
            isConnectX: event.isConnectX,
            hasFakeIP: event.hasFakeIP,
            pid: event.pid,
            errNo: event.errNo,
            latencyMs: event.latencyMs,
            suppressedCount: event.suppressedCount,
            fakeIPv4: event.fakeIPv4,
            port: event.port,
            processName: event.processName,
            target: event.target,
            detail: event.detail
        )
        nextSequenceID = seqID &+ 1

        if countStorage < capacity {
            let tail = (head + countStorage) % capacity
            storage[tail] = stored
            countStorage += 1
        } else {
            storage[head] = stored
            head = (head + 1) % capacity
            evictedCount &+= 1
        }

        stats.totalEvents &+= 1
        stats.suppressedCount &+= UInt64(stored.suppressedCount)
        switch stored.kind {
        case .tcpProxy:
            stats.proxiedCount &+= 1
        case .tcpDirect:
            stats.directCount &+= 1
        case .tcpError:
            stats.errorCount &+= 1
        case .dnsFakeIP, .dnsDirect, .dnsBlockedV6:
            stats.dnsCount &+= 1
        case .dnsError:
            stats.errorCount &+= 1
            stats.dnsCount &+= 1
        case .udpBlocked:
            stats.udpBlockedCount &+= 1
        case .execPreserved:
            stats.execPreservedCount &+= 1
        case .execStripped:
            stats.execStrippedCount &+= 1
        }
        return stored
    }

    public mutating func clear() {
        storage = Array(repeating: nil, count: capacity)
        head = 0
        countStorage = 0
        evictedCount = 0
        stats = InjectionTelemetryStats()
    }
}

/// Binary wire codec matching `HimalayaTelemPacket` (256 bytes, little-endian) in `C/proxy_common.h`.
public enum InjectionTelemetryPacketCodec {
    public static let packetSize: Int = 256
    public static let magic: UInt32 = 0x484D5431 // "HMT1"
    public static let version: UInt8 = 1
    public static let flagConnectX: UInt8 = 1 << 0
    public static let flagHasFakeIP: UInt8 = 1 << 1

    public static func decode(
        _ data: Data,
        expectedToken: UInt64? = nil,
        sequenceID: UInt64 = 0
    ) -> InjectionTelemetryEvent? {
        guard data.count == packetSize else { return nil }
        return data.withUnsafeBytes { raw in
            guard raw.count == packetSize else { return nil }

            let pktMagic = readUInt32LE(raw, offset: 0)
            guard pktMagic == magic else { return nil }

            let pktVersion = raw.load(fromByteOffset: 4, as: UInt8.self)
            guard pktVersion == version else { return nil }

            let rawKind = raw.load(fromByteOffset: 5, as: UInt8.self)
            guard let kind = InjectionTelemetryKind(rawValue: rawKind) else { return nil }

            let rawPhase = raw.load(fromByteOffset: 6, as: UInt8.self)
            let phase = InjectionTelemetryPhase(rawValue: rawPhase) ?? .none

            let flags = raw.load(fromByteOffset: 7, as: UInt8.self)
            let token = readUInt64LE(raw, offset: 8)
            if let expectedToken, token != expectedToken {
                return nil
            }

            let timestampMs = readUInt64LE(raw, offset: 16)
            let pid = Int32(bitPattern: readUInt32LE(raw, offset: 24))
            let errNo = Int32(bitPattern: readUInt32LE(raw, offset: 28))
            let latencyMs = readUInt32LE(raw, offset: 32)
            let suppressedCount = readUInt32LE(raw, offset: 36)
            let fakeIPv4 = readUInt32LE(raw, offset: 40)
            let port = readUInt16LE(raw, offset: 44)

            let procName = sanitizeText(readCString(raw, offset: 48, maxLength: 24))
            let target = sanitizeText(readCString(raw, offset: 72, maxLength: 128))
            let detail = sanitizeText(readCString(raw, offset: 200, maxLength: 56))

            let date: Date
            if timestampMs > 0 {
                date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
            } else {
                date = Date()
            }

            return InjectionTelemetryEvent(
                id: sequenceID,
                timestamp: date,
                kind: kind,
                phase: phase,
                isConnectX: (flags & flagConnectX) != 0,
                hasFakeIP: (flags & flagHasFakeIP) != 0,
                pid: pid,
                errNo: errNo,
                latencyMs: latencyMs,
                suppressedCount: suppressedCount,
                fakeIPv4: fakeIPv4,
                port: port,
                processName: procName.isEmpty ? "unknown" : procName,
                target: target,
                detail: detail
            )
        }
    }

    public static func encode(_ event: InjectionTelemetryEvent, token: UInt64) -> Data {
        var bytes = [UInt8](repeating: 0, count: packetSize)
        writeUInt32LE(&bytes, offset: 0, value: magic)
        bytes[4] = version
        bytes[5] = event.kind.rawValue
        bytes[6] = event.phase.rawValue
        var flags: UInt8 = 0
        if event.isConnectX { flags |= flagConnectX }
        if event.hasFakeIP { flags |= flagHasFakeIP }
        bytes[7] = flags
        writeUInt64LE(&bytes, offset: 8, value: token)
        let tsMs = UInt64(max(0.0, event.timestamp.timeIntervalSince1970 * 1000.0))
        writeUInt64LE(&bytes, offset: 16, value: tsMs)
        writeUInt32LE(&bytes, offset: 24, value: UInt32(bitPattern: event.pid))
        writeUInt32LE(&bytes, offset: 28, value: UInt32(bitPattern: event.errNo))
        writeUInt32LE(&bytes, offset: 32, value: event.latencyMs)
        writeUInt32LE(&bytes, offset: 36, value: event.suppressedCount)
        writeUInt32LE(&bytes, offset: 40, value: event.fakeIPv4)
        writeUInt16LE(&bytes, offset: 44, value: event.port)
        writeCString(&bytes, offset: 48, maxLength: 24, text: event.processName)
        writeCString(&bytes, offset: 72, maxLength: 128, text: event.target)
        writeCString(&bytes, offset: 200, maxLength: 56, text: event.detail)
        return Data(bytes)
    }

    /// Strips C0/C1 control characters, Unicode line/paragraph separators, zero-width formatters,
    /// and bidirectional spoofing code points to protect UI rendering and clipboard exports.
    public static func sanitizeText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) { continue }
            if v == 0x00AD || v == 0x061C || v == 0xFEFF { continue }
            if (0x200B...0x200F).contains(v) { continue }
            if (0x2028...0x202E).contains(v) { continue }
            if (0x2060...0x2069).contains(v) { continue }
            if (0xE0000...0xE007F).contains(v) { continue }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    private static func readUInt16LE(_ raw: UnsafeRawBufferPointer, offset: Int) -> UInt16 {
        let b0 = UInt16(raw[offset])
        let b1 = UInt16(raw[offset + 1]) << 8
        return b0 | b1
    }

    private static func readUInt32LE(_ raw: UnsafeRawBufferPointer, offset: Int) -> UInt32 {
        let b0 = UInt32(raw[offset])
        let b1 = UInt32(raw[offset + 1]) << 8
        let b2 = UInt32(raw[offset + 2]) << 16
        let b3 = UInt32(raw[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private static func readUInt64LE(_ raw: UnsafeRawBufferPointer, offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(raw, offset: offset))
        let hi = UInt64(readUInt32LE(raw, offset: offset + 4)) << 32
        return lo | hi
    }

    private static func readCString(_ raw: UnsafeRawBufferPointer, offset: Int, maxLength: Int) -> String {
        var len = 0
        while len < maxLength && raw[offset + len] != 0 {
            len += 1
        }
        guard len > 0 else { return "" }
        let slice = UnsafeBufferPointer(
            start: raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self),
            count: len
        )
        return String(decoding: slice, as: UTF8.self)
    }

    private static func writeUInt16LE(_ bytes: inout [UInt8], offset: Int, value: UInt16) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    private static func writeUInt32LE(_ bytes: inout [UInt8], offset: Int, value: UInt32) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    private static func writeUInt64LE(_ bytes: inout [UInt8], offset: Int, value: UInt64) {
        writeUInt32LE(&bytes, offset: offset, value: UInt32(truncatingIfNeeded: value))
        writeUInt32LE(&bytes, offset: offset + 4, value: UInt32(truncatingIfNeeded: value >> 32))
    }

    private static func writeCString(_ bytes: inout [UInt8], offset: Int, maxLength: Int, text: String) {
        guard maxLength > 1 else { return }
        let utf8 = Array(text.utf8)
        var copyLen = utf8.count
        if copyLen >= maxLength {
            copyLen = maxLength - 1
            while copyLen > 0 && (utf8[copyLen] & 0xC0) == 0x80 {
                copyLen -= 1
            }
        }
        for i in 0..<copyLen {
            bytes[offset + i] = utf8[i]
        }
        bytes[offset + copyLen] = 0
    }
}
